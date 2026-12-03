# Third-Party Notices

Notch Sixty is proprietary software and, since E21 G66b (3 Dec 2026), bundles no third-party source code or libraries.
The SOFA/AES69 reader, including its DEFLATE decoder and HDF5 subset reader, is in-house code in `core/src/sofa`, written from the
public RFC 1950, RFC 1951 and HDF5 file format specifications (see `docs/PROVENANCE.md`). The previously vendored libmysofa v1.3.4
(BSD 3-Clause) and the zlib link were removed. The app does **not** bundle upstream sample SOFA datasets.

## Interoperability references

The app includes interoperability for user-selected REW, EasyEffects and
CamillaDSP formats. Notch Sixty does not embed, link, or redistribute those
applications or their source code. Their names identify compatible
formats/workflows only and do not imply endorsement.

The shipping target also uses Apple platform frameworks/system libraries
supplied by the macOS SDK and operating system. Public DSP/acoustic literature
and public file-format/configuration specifications may inform independently
authored code; those references are not bundled third-party software.

The app icon/identity artwork is owner-controlled material documented in
`docs/archive/PR39_APP_IDENTITY_STATUS.md` and
`docs/archive/PR42_PROVENANCE_CLOSURE.md`.

Before adding any future dependency, record:

- component and version;
- source URL;
- license;
- whether it is linked into or bundled with the shipping application;
- whether it is used on the realtime path;
- reason for inclusion; and
- required attribution/license text.

GPL/AGPL dependencies are not permitted in production targets.
