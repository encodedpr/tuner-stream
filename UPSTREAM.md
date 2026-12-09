# Upstream components and pinned inputs

This repository contains integration scripts and tests. It does not vendor VM images, tuner firmware, a player executable or the minisatip binary.

The original integration scripts, tests and documentation are covered by this repository's [MIT License](LICENSE). That license does not replace the licenses of the third-party components listed here. The targeted release ZIPs contain project source and notices, rather than third-party executables or images.

## Streaming engine

- Project: [minisatip](https://github.com/catalinii/minisatip).
- Selected tag: `v2.0.226`.
- Source commit: `473810204decb19b328daa1f5e93dfdef9b7f3d4`.
- Archive: `https://api.github.com/repos/catalinii/minisatip/tarball/473810204decb19b328daa1f5e93dfdef9b7f3d4`.
- Archive SHA-256: `4c90f4f7ab4ad1d1d51fe5ae1cd89e65e2adc88bf133cf30927045563dfe7bfc`.
- Upstream license: [GPL-2.0](https://github.com/catalinii/minisatip/blob/v2.0.226/COPYING).

The optional native build and Dockerfile use Release mode and disable `NETCVCLIENT`, `SRT`, `DVBCSA`, `DVBCA`, `DDCI`, optional `CXX23` stacktrace support, and upstream tests. The selected engine still requires a compiler supporting its C++23 code. The version string records the tag and commit prefix. The native installer verifies the archive hash, rejects escaping archive paths and extracts regular files/directories only; symbolic and hard links are omitted.

Native installations retain source/build inputs and write source, compiler, configuration and executable hashes in local build/install provenance. These records may contain host names and filesystem paths and should remain local. Docker retains the upstream license in the runtime image. Its Debian base is version-tagged `13-slim`, rather than digest pinned; installed distribution package versions are not frozen by this repository.

## Windows bootstrap inputs

`dependencies.json` is the source of truth for the selected VirtualBox installer, Debian netinst ISO and portable VLC ZIP. Each record contains its version, official HTTPS source, filename and complete SHA-256. The Windows script verifies downloads before use and checks the VirtualBox installer's Oracle signature. A compatible existing installation or an explicitly supplied, hash-identified engine binary can be reused.

Updating a dependency requires reviewing the official source and published identity, updating its manifest record and rerunning relevant tests. Retain third-party notices and applicable source/build material when distributing binaries or images. The MIT grant for the original integration code does not relicense those dependencies.

## Linux dependencies

Python, DVB scanning tools, optional compiler/build dependencies and firmware come from the operator's existing distribution repositories or explicitly selected local inputs. The scripts do not enable additional package repositories. Kernel and firmware compatibility remains the host's responsibility.
