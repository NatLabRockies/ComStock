# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Build the CROP custom TSV zip from a ComStock TSV zip.

The CROP custom sample uses the ComStock sampling inputs with a small set of changes. This script
copies every file of the source zip into a new zip and applies those changes, so the custom zip can
be made again from the source at any time.

Changes in TARGET_VERSION:

* ``number_stories.json``: story option ``0`` is removed and the other options of that set are
  divided by their sum. ``wall_construction_type.tsv`` and ``resources/options_lookup.tsv`` have no
  row for 0 stories, so a sample that draws it stops the sampler.

The version number at the end of TARGET_VERSION increases with each change of the CROP files. Add
the new change to EDITS and raise the number.

Uses the standard library only. Run it from any folder::

    python make_crop_tsv_zip.py
"""
import argparse
import json
import os
import shutil
import zipfile

SOURCE_VERSION = 'v34'
TARGET_VERSION = 'v34crop1'
TSV_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'tsvs')


def zip_path(version):
    """Path of the zip that tsv_sampling.py reads for a TSV version."""
    return os.path.join(TSV_DIR, f'tsvs-{version}.zip')


def remove_story_option_zero(number_stories):
    """Remove option '0' from each set of number_stories that has it.

    The file is nested as sampling region, building type, size bin, and then one probability for
    each option. The other options of a changed set are divided by their sum, so the set still adds
    up to 1 and the options keep their proportions.

    :param number_stories: content of number_stories.json; changed in place
    :type number_stories: dict
    :return: one (sampling region, building type, size bin) tuple for each changed set
    :rtype: list
    """
    changed = []
    for region, building_types in number_stories.items():
        for building_type, size_bins in building_types.items():
            for size_bin, options in size_bins.items():
                if '0' not in options:
                    continue
                del options['0']
                total = sum(options.values())
                if total <= 0:
                    raise RuntimeError(
                        f'Set {(region, building_type, size_bin)} has no option left after story option 0 is removed.'
                    )
                for option in options:
                    options[option] = options[option] / total
                changed.append((region, building_type, size_bin))
    return changed


def _edit_number_stories(raw):
    number_stories = json.loads(raw)
    if not remove_story_option_zero(number_stories):
        raise RuntimeError('number_stories.json has no story option 0. Is the source zip already changed?')
    # json.dumps with its default settings writes the source file byte for byte, so only the changed set differs.
    return json.dumps(number_stories).encode('utf-8')


EDITS = {'number_stories.json': _edit_number_stories}
"""File name in the zip folder -> function that takes the file's bytes and returns the changed bytes."""


def build(source_zip, target_zip, source_version=SOURCE_VERSION, target_version=TARGET_VERSION):
    """Write target_zip as a copy of source_zip with the folder renamed and the EDITS applied.

    Each entry keeps its date and its compression, so two builds from one source hold equal content.

    :return: names of the files that were changed
    :rtype: list
    """
    if os.path.exists(target_zip):
        raise FileExistsError(f'{target_zip} exists. Delete it first, or raise the version number for a new change.')
    source_dir = f'tsvs-{source_version}/'
    target_dir = f'tsvs-{target_version}/'
    edited = []
    with zipfile.ZipFile(source_zip, 'r') as zin:
        infos = zin.infolist()
        for info in infos:
            if not info.filename.startswith(source_dir):
                raise RuntimeError(f'{info.filename} is not in the folder {source_dir} of {source_zip}.')
        missing = set(EDITS) - {info.filename[len(source_dir):] for info in infos}
        if missing:
            raise RuntimeError(f'{source_zip} does not have the files to change: {sorted(missing)}')
        zout = zipfile.ZipFile(target_zip, 'x')  # 'x' does not open a file that exists
        try:
            with zout:
                for info in infos:
                    name = info.filename[len(source_dir):]
                    new_info = zipfile.ZipInfo(target_dir + name, date_time=info.date_time)
                    new_info.compress_type = info.compress_type
                    new_info.external_attr = info.external_attr
                    new_info.create_system = info.create_system
                    if name in EDITS:
                        zout.writestr(new_info, EDITS[name](zin.read(info)))
                        edited.append(name)
                    elif info.is_dir():
                        zout.writestr(new_info, b'')
                    else:
                        # Two of the files are over 500 MB, so copy in pieces and not through memory.
                        with zin.open(info) as src, zout.open(new_info, 'w') as dst:
                            shutil.copyfileobj(src, dst, 1024 * 1024)
        except Exception:
            os.remove(target_zip)  # do not leave half a zip behind
            raise
    return edited


def main():
    parser = argparse.ArgumentParser(
        description=f'Build tsvs/tsvs-{TARGET_VERSION}.zip, the CROP custom TSV zip, from tsvs/tsvs-{SOURCE_VERSION}.zip'
    )
    parser.parse_args()
    edited = build(zip_path(SOURCE_VERSION), zip_path(TARGET_VERSION))
    print(f'Wrote {zip_path(TARGET_VERSION)}')
    print(f'Changed files: {", ".join(edited)}')
    print(f'Sampler version argument: {TARGET_VERSION}')


if __name__ == '__main__':
    main()
