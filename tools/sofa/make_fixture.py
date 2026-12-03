#!/usr/bin/env python3
"""Generates the small AES69 (SOFA) test fixtures under core/tests/fixtures/sofa (E21 S12 G66a).

Everything is synthesised here from a closed-form pattern: no third-party measurement data, no third-party SOFA file.
Needs h5py and numpy (pip install h5py numpy). Run from the repository root:
    python3 tools/sofa/make_fixture.py [output-dir]
The pattern functions below are mirrored in core/tests/test_sofa_reader.cpp; keep them in step.

Files written
  simple_hrir_chunked.sofa  SimpleFreeFieldHRIR, Data.IR chunked with shuffle + deflate (edge chunks on M and N), superblock
                            v0 / object header v1 (the layout netCDF-4 writes), one extra 1-D chunked dataset (100 chunks,
                            so the chunk B-tree has two levels).
  simple_hrir_spherical.sofa  the contiguous file with SourcePosition and ReceiverPosition stored as Type=spherical
                            (degrees, degrees, metres); the reader must serve Cartesian values (G66b).
  simple_hrir_contig.sofa   the same content, contiguous and uncompressed, plus big-endian and integer test variables.
  hdf5_modern.h5            not a SOFA file: libver=latest (superblock v3, object header v2, link messages, compact layout)
                            for the HDF5 reader tests.
"""
import sys
import os
import numpy as np
import h5py

M, R, E, N = 5, 2, 1, 96  # measurements, receivers, emitters, taps
FS = 48000.0


def ir_value(m, r, n):
    """Exactly representable in float32 so the reader can be compared bit for bit."""
    if n >= 24:
        return 0.0 if (n % 5) else float(((m * 7 + r * 3 + n) % 17) - 8) / 16.0
    return float(((m * 7 + r * 3 + n) % 17) - 8) / 16.0


def build_ir():
    return np.array([[[ir_value(m, r, n) for n in range(N)] for r in range(R)] for m in range(M)], dtype="<f8")


def source_position():
    return np.array([[72.0 * m, 5.0 * m - 10.0, 1.25] for m in range(M)], dtype="<f8")


def spherical_source():
    """(azimuth deg, elevation deg, radius m) per measurement, for the spherical-coordinate fixture."""
    return np.array([[30.0 * m, 10.0 * m - 20.0, 1.25 + 0.1 * m] for m in range(M)], dtype="<f8")


def write_sofa(path, chunked, vlen_global_type, spherical=False):
    with h5py.File(path, "w", libver="earliest") as f:
        scales = {}
        for name, size in (("M", M), ("R", R), ("E", E), ("N", N), ("I", 1), ("C", 3)):
            ds = f.create_dataset(name, data=np.zeros(size, dtype="<f4"), track_times=False)
            ds.make_scale(name)
            scales[name] = ds

        def var(name, data, dims, **kw):
            ds = f.create_dataset(name, data=data, track_times=False, **kw)
            for i, d in enumerate(dims):
                ds.dims[i].attach_scale(scales[d])
            return ds

        var("ListenerPosition", np.array([[0.0, 0.0, 0.0]], dtype="<f8"), "IC")
        var("ListenerUp", np.array([[0.0, 0.0, 1.0]], dtype="<f8"), "IC")
        var("ListenerView", np.array([[1.0, 0.0, 0.0]], dtype="<f8"), "IC")
        if spherical:
            rx = var("ReceiverPosition", np.array([[[90.0], [0.0], [0.09]], [[-90.0], [0.0], [0.09]]], dtype="<f8"), "RCI")
            rx.attrs.create("Type", np.bytes_(b"spherical"))  # fixed-length string attribute
            rx.attrs.create("Units", np.bytes_(b"degree, degree, metre"))
            sp = var("SourcePosition", spherical_source(), "MC")
            sp.attrs.create("Type", "spherical", dtype=h5py.string_dtype())  # variable-length string attribute
            sp.attrs.create("Units", "degree, degree, metre", dtype=h5py.string_dtype())
        else:
            var("ReceiverPosition", np.array([[[0.0], [0.09], [0.0]], [[0.0], [-0.09], [0.0]]], dtype="<f8"), "RCI")
            var("SourcePosition", source_position(), "MC")
        var("EmitterPosition", np.array([[[0.0], [0.0], [0.0]]], dtype="<f8"), "ECI")
        var("Data.SamplingRate", np.array([FS], dtype="<f8"), "I")
        var("Data.Delay", np.array([[3.0, 4.5]], dtype="<f8"), "IR")
        ir = build_ir()
        if chunked:
            var("Data.IR", ir, "MRN", chunks=(2, 2, 40), compression="gzip", compression_opts=6, shuffle=True)
            f.create_dataset("Test.Chunks", data=np.arange(200, dtype="<f4"), chunks=(2,), track_times=False)
        else:
            var("Data.IR", ir, "MRN")
            f.create_dataset("Test.BigEndian", data=np.array([1.5, -2.25, 1000.0, 0.0, 3.0, 4.0], dtype=">f4").reshape(2, 3), track_times=False)
            f.create_dataset("Test.Int16", data=np.array([-3, 0, 7, 32767], dtype="<i2"), track_times=False)
            f.create_dataset("Test.UInt8", data=np.array([0, 1, 255], dtype="u1"), track_times=False)
        # Global attributes: one group stored as fixed-length strings, one as variable-length strings.
        fixed = {"Conventions": "SOFA", "SOFAConventions": "SimpleFreeFieldHRIR", "Version": "2.1"}
        varlen = {"DataType": "FIR", "RoomType": "free field", "Title": "Notch Sixty synthetic test fixture"}
        for k, v in fixed.items():
            f.attrs.create(k, np.bytes_(v.encode()))
        for k, v in varlen.items():
            f.attrs.create(k, v, dtype=h5py.string_dtype())
        if not vlen_global_type:
            # swap which group is which in the second file so both string encodings carry DataType
            del f.attrs["DataType"]
            f.attrs.create("DataType", np.bytes_(b"FIR"))
        f.attrs.create("SamplingNote", np.float64(FS))  # a numeric attribute the reader must skip


def write_modern(path):
    with h5py.File(path, "w", libver="latest") as f:
        f.create_dataset("A", data=np.arange(6, dtype="<f8").reshape(2, 3) * 0.5, track_times=False)
        f.create_dataset("B", data=np.array([10, 20, 30, 40], dtype="<i4"), track_times=False)
        dcpl = h5py.h5p.create(h5py.h5p.DATASET_CREATE)
        dcpl.set_layout(h5py.h5d.COMPACT)
        dcpl.set_obj_track_times(False)
        space = h5py.h5s.create_simple((4,))
        dset = h5py.h5d.create(f.id, b"Compact", h5py.h5t.IEEE_F32LE, space, dcpl)
        dset.write(h5py.h5s.ALL, h5py.h5s.ALL, np.array([1.0, 2.0, 3.0, 4.0], dtype="<f4"))
        f.attrs.create("Name", "modern", dtype=h5py.string_dtype())
        f.attrs.create("Fixed", np.bytes_(b"abc"))


if __name__ == "__main__":
    out = sys.argv[1] if len(sys.argv) > 1 else os.path.join("core", "tests", "fixtures", "sofa")
    os.makedirs(out, exist_ok=True)
    write_sofa(os.path.join(out, "simple_hrir_chunked.sofa"), True, True)
    write_sofa(os.path.join(out, "simple_hrir_contig.sofa"), False, False)
    write_sofa(os.path.join(out, "simple_hrir_spherical.sofa"), False, False, spherical=True)
    write_modern(os.path.join(out, "hdf5_modern.h5"))
