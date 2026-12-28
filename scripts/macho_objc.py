#!/usr/bin/env python3
"""
Lightweight Mach-O / Objective-C metadata reader (no third-party deps).

Reads arm64 Mach-O images directly from disk (via mmap) and reconstructs:
  - Load commands (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_RPATH, etc.)
  - Segments / sections (vmaddr -> file offset mapping)
  - Objective-C classes (__objc_classlist + metaclasses)
  - Objective-C categories (__objc_catlist / __objc_catlist2)
  - Instance / class method lists (absolute + relative method lists)
  - Ivars and properties
  - C string / selector tables (__objc_classname, __objc_methname, __objc_selrefs)

Handles dyld chained-fixup rebase pointers (DYLD_CHAINED_PTR_64, ptr format 2)
by masking the 36-bit target field. Bind pointers are not resolved (they only
appear for imported symbols, never for local ObjC metadata targets).
"""

from __future__ import annotations

import mmap
import os
import struct
from dataclasses import dataclass, field
from typing import Iterable, Optional

# Load commands
LC_SEGMENT_64 = 0x19
LC_SYMTAB = 0x2
LC_DYSYMTAB = 0xB
LC_LOAD_DYLIB = 0xC
LC_ID_DYLIB = 0xD
LC_LOAD_WEAK_DYLIB = 0x80000018
LC_REEXPORT_DYLIB = 0x8000001F
LC_LAZY_LOAD_DYLIB = 0x20
LC_LOAD_UPWARD_DYLIB = 0x80000023
LC_RPATH = 0x8000001C
LC_DYLD_CHAINED_FIXUPS = 0x80000034
LC_BUILD_VERSION = 0x32
LC_VERSION_MIN_IPHONEOS = 0x25

DYLIB_LOAD_COMMANDS = {
    LC_LOAD_DYLIB: "LC_LOAD_DYLIB",
    LC_ID_DYLIB: "LC_ID_DYLIB",
    LC_LOAD_WEAK_DYLIB: "LC_LOAD_WEAK_DYLIB",
    LC_REEXPORT_DYLIB: "LC_REEXPORT_DYLIB",
    LC_LAZY_LOAD_DYLIB: "LC_LAZY_LOAD_DYLIB",
    LC_LOAD_UPWARD_DYLIB: "LC_LOAD_UPWARD_DYLIB",
}

PTR_MASK_36 = 0xFFFFFFFFF
DATA_MASK = ~0x7


@dataclass
class Segment:
    name: str
    vmaddr: int
    vmsize: int
    fileoff: int
    filesize: int


@dataclass
class Section:
    segname: str
    sectname: str
    addr: int
    size: int
    offset: int
    flags: int
    reserved1: int = 0
    reserved2: int = 0
    reserved3: int = 0


@dataclass
class DylibCommand:
    kind: str
    name: str
    current_version: Optional[str] = None
    compatibility_version: Optional[str] = None


@dataclass
class ObjCClass:
    name: str
    vmaddr: int
    superclass: str = ""
    instance_methods: set[str] = field(default_factory=set)
    class_methods: set[str] = field(default_factory=set)
    instance_method_types: dict[str, str] = field(default_factory=dict)
    class_method_types: dict[str, str] = field(default_factory=dict)
    ivars: dict[str, str] = field(default_factory=dict)  # name -> type encoding
    properties: set[str] = field(default_factory=set)
    protocols: set[str] = field(default_factory=set)
    is_swift: bool = False

    def all_methods(self) -> set[str]:
        return self.instance_methods | self.class_methods


def _cstr(buf: mmap.mmap, off: int, limit: int = 512) -> str:
    if off < 0 or off >= len(buf):
        return ""
    end = buf.find(b"\x00", off, min(off + limit, len(buf)))
    if end < 0:
        end = min(off + limit, len(buf))
    return bytes(buf[off:end]).decode("utf-8", "replace")


def _version_str(v: int) -> str:
    return f"{(v >> 16) & 0xFFFF}.{(v >> 8) & 0xFF}.{v & 0xFF}"


def decode_ptr(raw: int) -> int:
    """Decode a plain pointer or a DYLD_CHAINED_PTR_64 rebase target."""
    if raw == 0:
        return 0
    return raw & PTR_MASK_36


class MachOImage:
    def __init__(self, path: str, *, load_objc: bool = True, verbose: bool = False,
                 class_filter: Optional[Iterable[str]] = None):
        self.path = os.fspath(path)
        self.verbose = verbose
        self._class_filter: Optional[set[str]] = set(class_filter) if class_filter is not None else None
        self._fh = open(self.path, "rb")
        self.buf = mmap.mmap(self._fh.fileno(), 0, access=mmap.ACCESS_READ)
        self.size = len(self.buf)
        self.segments: list[Segment] = []
        self.sections: list[Section] = []
        self.dylibs: list[DylibCommand] = []
        self.rpaths: list[str] = []
        self.cputype = 0
        self.filetype = 0
        self.flags = 0
        self.load_command_names: list[str] = []
        self.objc_classes: dict[str, ObjCClass] = {}
        self.objc_categories: list[tuple[str, str, set[str], set[str]]] = []
        self.symtab_offset = 0
        self.symtab_count = 0
        self.strtab_offset = 0
        self.strtab_size = 0
        self._cls_section: Optional[Section] = None
        self._cat_sections: list[Section] = []
        self._parse_header()
        self._parse_load_commands()
        if load_objc:
            self._parse_objc()

    # ------------------------------------------------------------------ header
    def _parse_header(self) -> None:
        magic = self.buf[0:4]
        if magic == b"\xcf\xfa\xed\xfe":
            self.is64 = True
        elif magic == b"\xce\xfa\xed\xfe":
            self.is64 = False
        else:
            raise ValueError(f"{self.path}: not a little-endian Mach-O (magic={magic.hex()})")
        if self.is64:
            (_, self.cputype, _cpusub, self.filetype, ncmds, sizeofcmds,
             self.flags, _reserved) = struct.unpack_from("<IIIIIIII", self.buf, 0)
            self._lc_start = 32
        else:
            (_, self.cputype, _cpusub, self.filetype, ncmds, sizeofcmds,
             self.flags) = struct.unpack_from("<IIIIIII", self.buf, 0)
            self._lc_start = 28
        self._ncmds = ncmds
        self._sizeofcmds = sizeofcmds

    def _parse_load_commands(self) -> None:
        off = self._lc_start
        for _ in range(self._ncmds):
            if off + 8 > len(self.buf):
                break
            cmd, cmdsize = struct.unpack_from("<II", self.buf, off)
            if cmdsize < 8:
                break
            if cmd == LC_SEGMENT_64:
                segname = _cstr(self.buf, off + 8, 16)
                vmaddr, vmsize, fileoff, filesize, maxprot, initprot, nsects, sflags = (
                    struct.unpack_from("<QQQQIIII", self.buf, off + 24)
                )
                seg = Segment(segname, vmaddr, vmsize, fileoff, filesize)
                self.segments.append(seg)
                so = off + 72
                for _s in range(nsects):
                    sectname = _cstr(self.buf, so, 16)
                    sseg = _cstr(self.buf, so + 16, 16)
                    addr, size = struct.unpack_from("<QQ", self.buf, so + 32)
                    (offset, _align, _reloff, _nreloc, flags,
                     r1, r2, r3) = struct.unpack_from("<IIIIIIII", self.buf, so + 48)
                    if size > 0:
                        sec = Section(sseg, sectname, addr, size, offset, flags, r1, r2, r3)
                        self.sections.append(sec)
                        if sectname == "__objc_classlist":
                            self._cls_section = sec
                        elif sectname in ("__objc_catlist", "__objc_catlist2"):
                            self._cat_sections.append(sec)
                    so += 80
            elif cmd in DYLIB_LOAD_COMMANDS:
                name_off = struct.unpack_from("<I", self.buf, off + 8)[0]
                name = _cstr(self.buf, off + name_off, 512)
                ts, cur, compat = struct.unpack_from("<III", self.buf, off + 12)
                self.dylibs.append(DylibCommand(
                    DYLIB_LOAD_COMMANDS[cmd], name, _version_str(cur), _version_str(compat)))
            elif cmd == LC_RPATH:
                name_off = struct.unpack_from("<I", self.buf, off + 8)[0]
                self.rpaths.append(_cstr(self.buf, off + name_off, 512))
            elif cmd == LC_SYMTAB:
                self.symtab_offset, self.symtab_count, self.strtab_offset, self.strtab_size = (
                    struct.unpack_from("<IIII", self.buf, off + 8)
                )
            elif cmd == LC_DYLD_CHAINED_FIXUPS:
                pass
            off += cmdsize

    # ---------------------------------------------------------------- vm / io
    def vm_to_off(self, vmaddr: int) -> Optional[int]:
        if vmaddr == 0:
            return None
        for seg in self.segments:
            if seg.fileoff == 0 and seg.filesize == 0:
                continue
            if seg.vmaddr <= vmaddr < seg.vmaddr + seg.filesize:
                off = seg.fileoff + (vmaddr - seg.vmaddr)
                if 0 <= off < self.size:
                    return off
        return None

    def read_u32(self, vmaddr: int) -> int:
        off = self.vm_to_off(vmaddr)
        if off is None or off + 4 > self.size:
            return 0
        return struct.unpack_from("<I", self.buf, off)[0]

    def read_u64(self, vmaddr: int) -> int:
        off = self.vm_to_off(vmaddr)
        if off is None or off + 8 > self.size:
            return 0
        return struct.unpack_from("<Q", self.buf, off)[0]

    def read_ptr(self, vmaddr: int) -> int:
        return decode_ptr(self.read_u64(vmaddr))

    def read_cstr_vm(self, vmaddr: int, limit: int = 512) -> str:
        off = self.vm_to_off(vmaddr)
        if off is None:
            return ""
        return _cstr(self.buf, off, limit)

    def section_data(self, sectname: str, segname: Optional[str] = None) -> bytes:
        for sec in self.sections:
            if sec.sectname == sectname and (segname is None or sec.segname == segname):
                return self.buf[sec.offset:sec.offset + sec.size]
        return b""

    def section_vmaddrs(self, sectname: str) -> list[int]:
        for sec in self.sections:
            if sec.sectname == sectname:
                n = sec.size // 8
                off = sec.offset
                vals = struct.unpack_from(f"<{n}Q", self.buf, off) if n else ()
                return [decode_ptr(v) for v in vals]
        return []

    # -------------------------------------------------------------------- ObjC
    def _parse_objc(self) -> None:
        if self._cls_section is None:
            # Dylibs may keep classes in __DATA_CONST/__DATA; section list still has it.
            return
        sec = self._cls_section
        n = sec.size // 8
        raw = struct.unpack_from(f"<{n}Q", self.buf, sec.offset) if n else ()
        for entry in raw:
            cls_vm = decode_ptr(entry)
            if cls_vm == 0:
                continue
            self._parse_class(cls_vm)
        # Categories add methods to existing classes.
        for csec in self._cat_sections:
            cn = csec.size // 8
            craw = struct.unpack_from(f"<{cn}Q", self.buf, csec.offset) if cn else ()
            for entry in craw:
                cat_vm = decode_ptr(entry)
                if cat_vm:
                    self._parse_category(cat_vm)

    def _read_class_ro(self, cls_vm: int) -> Optional[int]:
        # class_t: isa, superclass, cache, vtable, data
        data_raw = self.read_u64(cls_vm + 32)
        if data_raw == 0:
            return None
        ro = decode_ptr(data_raw) & DATA_MASK
        return ro or None

    def _read_method_list(self, list_vm: int) -> list[tuple[str, str]]:
        """Return [(selector_name, objc_type_encoding), ...] for a method_list_t."""
        if list_vm == 0:
            return []
        off = self.vm_to_off(list_vm)
        if off is None or off + 8 > self.size:
            return []
        flags_entsize, count = struct.unpack_from("<II", self.buf, off)
        if count == 0 or count > 20000:
            return []
        methods: list[tuple[str, str]] = []
        if flags_entsize & 0x80000000:
            # Relative method list.
            entsize = flags_entsize & 0xFFFF
            if entsize < 12:
                entsize = 12
            direct = bool(flags_entsize & 0x40000000)
            for i in range(count):
                eoff = off + 8 + i * entsize
                if eoff + 12 > self.size:
                    break
                name_rel, types_rel = struct.unpack_from("<ii", self.buf, eoff)
                name_field_vm = list_vm + 8 + i * entsize
                target = name_field_vm + name_rel
                if direct:
                    s = self.read_cstr_vm(target, 512)
                else:
                    # target points at a selector-ref slot (chained pointer to C string)
                    t_off = self.vm_to_off(target & PTR_MASK_36)
                    if t_off is not None and t_off + 8 <= self.size:
                        rawp = struct.unpack_from("<Q", self.buf, t_off)[0]
                        ptr = decode_ptr(rawp)
                        s = self.read_cstr_vm(ptr, 512)
                    else:
                        s = self.read_cstr_vm(target, 512)
                t = self.read_cstr_vm(name_field_vm + 4 + types_rel, 512)
                if s:
                    methods.append((s, t))
        else:
            entsize = flags_entsize & 0xFFFF
            if entsize < 24:
                entsize = 24
            for i in range(count):
                eoff = off + 8 + i * entsize
                if eoff + 24 > self.size:
                    break
                name_ptr, types_ptr, _imp = struct.unpack_from("<QQQ", self.buf, eoff)
                s = self.read_cstr_vm(decode_ptr(name_ptr), 512)
                t = self.read_cstr_vm(decode_ptr(types_ptr), 512)
                if s:
                    methods.append((s, t))
        return methods

    def _read_protocol_list(self, list_vm: int) -> list[str]:
        names: list[str] = []
        if list_vm == 0:
            return names
        count = self.read_u64(list_vm)
        if count == 0 or count > 2000:
            return names
        for i in range(count):
            proto = self.read_ptr(list_vm + 8 + i * 8)
            if proto:
                pname = self.read_cstr_vm(self.read_ptr(proto + 8), 256)
                if pname:
                    names.append(pname)
        return names

    def _read_ivars(self, ivars_vm: int) -> dict[str, str]:
        out: dict[str, str] = {}
        if ivars_vm == 0:
            return out
        off = self.vm_to_off(ivars_vm)
        if off is None or off + 8 > self.size:
            return out
        entsize, count = struct.unpack_from("<II", self.buf, off)
        if entsize < 32 or count > 4000:
            return out
        for i in range(count):
            eoff = off + 8 + i * entsize
            if eoff + 24 > self.size:
                break
            name_ptr, type_ptr = struct.unpack_from("<QQ", self.buf, eoff + 8)
            iname = self.read_cstr_vm(decode_ptr(name_ptr), 256)
            itype = self.read_cstr_vm(decode_ptr(type_ptr), 512)
            if iname:
                out[iname] = itype
        return out

    def _read_properties(self, props_vm: int) -> set[str]:
        out: set[str] = set()
        if props_vm == 0:
            return out
        off = self.vm_to_off(props_vm)
        if off is None or off + 8 > self.size:
            return out
        entsize, count = struct.unpack_from("<II", self.buf, off)
        if entsize < 16 or count > 4000:
            return out
        for i in range(count):
            eoff = off + 8 + i * entsize
            if eoff + 8 > self.size:
                break
            name_ptr = struct.unpack_from("<Q", self.buf, eoff)[0]
            pname = self.read_cstr_vm(decode_ptr(name_ptr), 256)
            if pname:
                out.add(pname)
        return out

    def _parse_class(self, cls_vm: int) -> None:
        ro = self._read_class_ro(cls_vm)
        if ro is None:
            return
        name = self.read_cstr_vm(self.read_ptr(ro + 24), 256)
        if not name:
            return
        if self._class_filter is not None and name not in self._class_filter:
            return
        super_vm = self.read_ptr(cls_vm + 8)
        super_name = ""
        if super_vm:
            if self._class_filter is not None:
                sro = self._read_class_ro(super_vm)
                if sro:
                    super_name = self.read_cstr_vm(self.read_ptr(sro + 24), 256)
            else:
                sro = self._read_class_ro(super_vm)
                if sro:
                    super_name = self.read_cstr_vm(self.read_ptr(sro + 24), 256)
        flags = self.read_u32(ro)
        objc = ObjCClass(
            name=name,
            vmaddr=cls_vm,
            superclass=super_name,
            is_swift=bool(flags & 0x1),  # RO_META uses bit 0; Swift classes often 0x1 on class_ro flags
        )
        for mname, mtypes in self._read_method_list(self.read_ptr(ro + 32)):
            objc.instance_methods.add(mname)
            objc.instance_method_types[mname] = mtypes
        objc.protocols.update(self._read_protocol_list(self.read_ptr(ro + 40)))
        objc.ivars.update(self._read_ivars(self.read_ptr(ro + 48)))
        objc.properties.update(self._read_properties(self.read_ptr(ro + 64)))
        # Metaclass class methods: isa points to metaclass class_t.
        meta_vm = self.read_ptr(cls_vm)
        if meta_vm and meta_vm != cls_vm:
            mro = self._read_class_ro(meta_vm)
            if mro:
                for mname, mtypes in self._read_method_list(self.read_ptr(mro + 32)):
                    objc.class_methods.add(mname)
                    objc.class_method_types[mname] = mtypes
        # If duplicate (category-loaded), merge.
        prev = self.objc_classes.get(name)
        if prev is not None:
            prev.instance_methods.update(objc.instance_methods)
            prev.class_methods.update(objc.class_methods)
            prev.instance_method_types.update(objc.instance_method_types)
            prev.class_method_types.update(objc.class_method_types)
            prev.ivars.update(objc.ivars)
            prev.properties.update(objc.properties)
            prev.protocols.update(objc.protocols)
        else:
            self.objc_classes[name] = objc

    def _parse_category(self, cat_vm: int) -> None:
        cat_name = self.read_cstr_vm(self.read_ptr(cat_vm), 256)
        cls_vm = self.read_ptr(cat_vm + 8)
        if cls_vm == 0:
            return
        ro = self._read_class_ro(cls_vm)
        if ro is None:
            return
        cls_name = self.read_cstr_vm(self.read_ptr(ro + 24), 256)
        if self._class_filter is not None and cls_name not in self._class_filter:
            return
        inst_list = self._read_method_list(self.read_ptr(cat_vm + 16))
        cls_list = self._read_method_list(self.read_ptr(cat_vm + 24))
        inst = {m for m, _t in inst_list}
        clsm = {m for m, _t in cls_list}
        self.objc_categories.append((cls_name, cat_name, inst, clsm))
        existing = self.objc_classes.get(cls_name)
        if existing is not None:
            existing.instance_methods.update(inst)
            existing.class_methods.update(clsm)
            for m, t in inst_list:
                existing.instance_method_types.setdefault(m, t)
            for m, t in cls_list:
                existing.class_method_types.setdefault(m, t)
            existing.protocols.update(self._read_protocol_list(self.read_ptr(cat_vm + 32)))
            existing.properties.update(self._read_properties(self.read_ptr(cat_vm + 40)))

    # ------------------------------------------------------------- query utils
    def all_class_names(self) -> set[str]:
        return set(self.objc_classes.keys())

    def all_method_names(self) -> set[str]:
        out: set[str] = set()
        for c in self.objc_classes.values():
            out.update(c.instance_methods)
            out.update(c.class_methods)
        return out

    def all_ivar_names(self) -> set[str]:
        out: set[str] = set()
        for c in self.objc_classes.values():
            out.update(c.ivars.keys())
        return out

    def close(self) -> None:
        try:
            self.buf.close()
        finally:
            self._fh.close()

    def __enter__(self) -> "MachOImage":
        return self

    def __exit__(self, *exc) -> None:
        self.close()
