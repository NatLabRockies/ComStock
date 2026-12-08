"""
Version labels and publication paths for the Commercial Gap model outputs.

The gap is EIA-930 demand minus the ComStock, ResStock and industrial profiles (and losses and transportation), so a
gap output is only meaningful together with the versions of the components it was computed from. Every output run
goes to a folder named by `output_version_tag`, and `gap_model_manifest.json` in that folder records the versions
and options. The manifest is uploaded with the files, so the published gap always states what it was built from.
"""
import re

# bump when a change in the gap code changes the published gap for the same component versions
GAP_MODEL_VERSION = '2.0.0'

OEDI_BUCKET = 'oedi-data-lake'
OEDI_EULP_PREFIX = 'nrel-pds-building-stock/end-use-load-profiles-for-us-building-stock'
OEDI_GAP_FOLDER = 'commercial_gap_model'
MANIFEST_NAME = 'gap_model_manifest.json'

# ComStock versions as used in the postprocessing code, e.g. 'amy2018_r3_2025' -> weather amy2018, release 3, 2025
_COMSTOCK_VERSION = re.compile(r'^(?P<weather>(?:amy|tmy)\d{0,4})_r(?P<release>\d+)_(?P<year>\d{4})$')


def slug(text):
    """Lower-case file-name-safe label: 'First Energy PA' -> 'first_energy_pa', 'PG&E' -> 'pgande'."""
    return re.sub(r'[^a-z0-9]+', '_', text.lower().replace('&', 'and')).strip('_')


def parse_comstock_version(comstock_version):
    """Split a ComStock version like 'amy2018_r3_2025' into its weather, release number and publication year."""
    m = _COMSTOCK_VERSION.match(comstock_version)
    if not m:
        raise ValueError(f"ComStock version '{comstock_version}' does not match '<weather>_r<release>_<year>', e.g. 'amy2018_r3_2025'")
    return {'weather': m['weather'], 'release': int(m['release']), 'year': int(m['year'])}


def oedi_release_name(comstock_version):
    """OEDI release folder name of a ComStock version: 'amy2018_r3_2025' -> 'comstock_amy2018_release_3'."""
    v = parse_comstock_version(comstock_version)
    return f"comstock_{v['weather']}_release_{v['release']}"


def oedi_gap_prefix(comstock_version):
    """
    S3 key prefix (no bucket, trailing '/') of the gap model folder in the ComStock release on OEDI:
    'amy2018_r3_2025' -> 'nrel-pds-building-stock/end-use-load-profiles-for-us-building-stock/2025/comstock_amy2018_release_3/commercial_gap_model/'
    """
    v = parse_comstock_version(comstock_version)
    return f"{OEDI_EULP_PREFIX}/{v['year']}/{oedi_release_name(comstock_version)}/{OEDI_GAP_FOLDER}/"


def oedi_gap_url(comstock_version):
    return f's3://{OEDI_BUCKET}/{oedi_gap_prefix(comstock_version)}'


def output_version_tag(comstock_version, resstock_version, industrial_version):
    """
    Folder name for one gap run, from the versions of the three modeled sectors, e.g.
    'com_amy2018_r3_2025__res_2024_amy2018_release_2__ind_lrd_first_energy_pa'.
    """
    return f'com_{comstock_version}__res_{resstock_version}__ind_{industrial_version}'
