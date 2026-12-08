# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
"""Tests of the CROP custom TSV zip and of the script that builds it.

They compare the committed custom zip with its source zip, so they need no sampler run.
"""
import csv
import io
import json
import math
import zipfile
from pathlib import Path

import pytest

import make_crop_tsv_zip as mk

REPO_DIR = Path(__file__).resolve().parents[2]
LOOKUP_FILE = REPO_DIR / 'resources' / 'options_lookup.tsv'
SOURCE_ZIP = Path(mk.zip_path(mk.SOURCE_VERSION))
TARGET_ZIP = Path(mk.zip_path(mk.TARGET_VERSION))
CHANGED_SET = ('39', 'retail', '0')


def zip_index(path, version):
    """File name without the folder -> (size, CRC-32), for each file of a TSV zip.

    The zip directory holds both numbers, so no file is unpacked (two of them are over 500 MB).
    """
    folder = f'tsvs-{version}/'
    with zipfile.ZipFile(path) as z:
        for info in z.infolist():
            assert info.filename.startswith(folder), f'{info.filename} is not in the folder {folder}'
        return {info.filename[len(folder):]: (info.file_size, info.CRC) for info in z.infolist() if not info.is_dir()}


def read_member(path, version, name):
    with zipfile.ZipFile(path) as z:
        return z.read(f'tsvs-{version}/{name}')


def story_sets(number_stories):
    """(sampling region, building type, size bin) -> {option: probability}."""
    return {
        (region, building_type, size_bin): options
        for region, building_types in number_stories.items()
        for building_type, size_bins in building_types.items()
        for size_bin, options in size_bins.items()
    }


@pytest.fixture(scope='module')
def source_index():
    return zip_index(SOURCE_ZIP, mk.SOURCE_VERSION)


@pytest.fixture(scope='module')
def target_index():
    return zip_index(TARGET_ZIP, mk.TARGET_VERSION)


@pytest.fixture(scope='module')
def source_sets():
    return story_sets(json.loads(read_member(SOURCE_ZIP, mk.SOURCE_VERSION, 'number_stories.json')))


@pytest.fixture(scope='module')
def target_sets():
    return story_sets(json.loads(read_member(TARGET_ZIP, mk.TARGET_VERSION, 'number_stories.json')))


def test_zip_has_the_folder_the_sampler_reads():
    # tsv_sampling.py opens tsvs/tsvs-<version>.zip and reads the folder tsvs-<version>/ inside it.
    with zipfile.ZipFile(TARGET_ZIP) as z:
        assert f'tsvs-{mk.TARGET_VERSION}/' in z.namelist()
        assert all(name.startswith(f'tsvs-{mk.TARGET_VERSION}/') for name in z.namelist())


def test_same_files_as_the_source(source_index, target_index):
    assert len(source_index) == 101
    assert sorted(target_index) == sorted(source_index)


def test_only_number_stories_differs(source_index, target_index):
    differ = [name for name in source_index if source_index[name] != target_index[name]]
    assert differ == ['number_stories.json']


def test_no_story_option_zero(target_sets):
    assert [key for key, options in target_sets.items() if '0' in options] == []


def test_source_has_story_option_zero_in_one_set(source_sets):
    # The reason for the custom zip. If this fails, the source zip changed and the edit needs a review.
    assert [key for key, options in source_sets.items() if '0' in options] == [CHANGED_SET]


def test_only_one_set_differs(source_sets, target_sets):
    assert len(source_sets) == 1814
    assert list(target_sets) == list(source_sets)
    assert [key for key in source_sets if source_sets[key] != target_sets[key]] == [CHANGED_SET]


def test_changed_set_keeps_the_other_options_in_proportion(source_sets, target_sets):
    old = dict(source_sets[CHANGED_SET])
    new = target_sets[CHANGED_SET]
    p_zero = old.pop('0')
    assert list(new) == list(old)
    for option in old:
        assert new[option] == pytest.approx(old[option] / (1 - p_zero), rel=1e-12)
    assert sum(new.values()) == pytest.approx(1.0, abs=1e-12)


def test_each_set_sums_to_one(target_sets):
    not_one = [key for key, options in target_sets.items() if not math.isclose(sum(options.values()), 1.0, abs_tol=1e-9)]
    assert not_one == []


def test_each_story_option_has_a_wall_row_and_a_lookup_row(target_sets):
    # A story option with no wall_construction_type row stops the sampler ("TSV lookup reduced to 0").
    # A story option with no lookup row stops buildstockbatch and BuildExistingModel.
    drawable = {option for options in target_sets.values() for option, p in options.items() if p > 0}

    wall_text = read_member(TARGET_ZIP, mk.TARGET_VERSION, 'wall_construction_type.tsv').decode('utf-8')
    wall = list(csv.reader(io.StringIO(wall_text), delimiter='\t'))
    wall_stories = {row[wall[0].index('Dependency=number_stories')] for row in wall[1:]}
    assert drawable - wall_stories == set()

    with open(LOOKUP_FILE, newline='') as f:
        lookup_stories = {row[1] for row in csv.reader(f, delimiter='\t') if len(row) > 1 and row[0] == 'number_stories'}
    assert drawable - lookup_stories == set()


def test_build_gives_the_committed_zip(tmp_path, target_index):
    built = tmp_path / TARGET_ZIP.name
    assert mk.build(SOURCE_ZIP, built) == ['number_stories.json']
    assert zip_index(built, mk.TARGET_VERSION) == target_index
    with zipfile.ZipFile(built) as z, zipfile.ZipFile(TARGET_ZIP) as committed:
        assert z.namelist() == committed.namelist()
        assert z.testzip() is None


def test_build_does_not_overwrite(tmp_path):
    built = tmp_path / TARGET_ZIP.name
    built.write_bytes(b'keep me')
    with pytest.raises(FileExistsError):
        mk.build(SOURCE_ZIP, built)
    assert built.read_bytes() == b'keep me'


def test_remove_story_option_zero_on_a_small_example():
    data = {'1': {'retail': {'0': {'0': 0.2, '1': 0.6, '2': 0.2}, '1': {'1': 1.0}}}}
    assert mk.remove_story_option_zero(data) == [('1', 'retail', '0')]
    assert data['1']['retail']['0'] == {'1': pytest.approx(0.75), '2': pytest.approx(0.25)}
    assert data['1']['retail']['1'] == {'1': 1.0}
