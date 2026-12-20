"""Validate the package PE architecture, AppContainer flags and CRT imports."""

import sys
import zipfile
from pathlib import Path

import pefile

MACHINES = {'arm': 0x01C4, 'arm64': 0xAA64}
RUNTIMES = ('msvcp140', 'vcruntime140', 'vccorlib140', 'concrt140')
APPCONTAINER = 0x1000


def validate(stage, vclibs, arch):
    stage = Path(stage)
    with zipfile.ZipFile(vclibs) as archive:
        crt = {Path(name).name.lower() for name in archive.namelist() if name.lower().endswith('.dll')}
    for name in ('Gecko.exe', 'mozglue.dll', 'xul.dll'):
        if not (stage / name).is_file():
            raise ValueError(f'Missing {name}')
    for path in stage.rglob('*'):
        if path.suffix.lower() not in ('.exe', '.dll'):
            continue
        if path.name.lower().startswith(RUNTIMES):
            raise ValueError(f'Use the VCLibs framework for {path.name}')
        with pefile.PE(str(path), fast_load=True) as image:
            if image.FILE_HEADER.Machine != MACHINES[arch]:
                raise ValueError(f'{path.name}: wrong PE machine {image.FILE_HEADER.Machine:#06x}')
            if not image.OPTIONAL_HEADER.DllCharacteristics & APPCONTAINER:
                raise ValueError(f'{path.name}: missing AppContainer PE flag')
            image.parse_data_directories(directories=[1, 13])
            for table in ('DIRECTORY_ENTRY_IMPORT', 'DIRECTORY_ENTRY_DELAY_IMPORT'):
                for entry in getattr(image, table, []):
                    name = entry.dll.decode('ascii').lower()
                    if name.startswith(RUNTIMES) and name not in crt:
                        raise ValueError(f'{path.name} imports {name}, absent from {Path(vclibs).name}')
    print(f'{arch}: package architecture, AppContainer flags and VCLibs imports passed')


if __name__ == '__main__':
    validate(*sys.argv[1:])\n