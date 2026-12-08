#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Run the Commercial Gap model, write its outputs and summary report, and optionally upload them to OEDI.

Outputs go to gap/output/commercial_gap_model/{version tag}/, where the tag names the ComStock, ResStock and
industrial versions (see versioning.py). Examples:

    python run_commercial_gap.py                                  # build and write outputs, no upload
    python run_commercial_gap.py --upload-oedi                    # ... then show what would be uploaded (dry run)
    python run_commercial_gap.py --upload-oedi --execute --aws-profile oedi   # ... and upload
"""
import argparse
import logging

from comstockpostproc.gap.commercialgap import CommercialGap
from comstockpostproc.gap.versioning import oedi_gap_url

logging.basicConfig(level='INFO')  # Use DEBUG, INFO, or WARNING
logger = logging.getLogger(__name__)


def parse_args(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--comstock-version', default='amy2018_r3_2025')
    p.add_argument('--resstock-version', default='2024_amy2018_release_2')
    p.add_argument('--basis-lrd-name', default='First Energy PA', help='load research data the industrial profile is built from')
    p.add_argument('--industrial-model', choices=['lrd', 'eer'], default='lrd',
                   help="'eer': state model fitted to restricted EER data (needs --industrial-coefficients; cannot be uploaded)")
    p.add_argument('--industrial-coefficients', default=None, help='fitted EER coefficient JSON (restricted folder)')
    p.add_argument('--truth-data-version', default='v01')
    p.add_argument('--reload', action='store_true',
                   help='reuse processed inputs in gap_processed when their parameters match (default: rebuild them)')
    p.add_argument('--keep-negative-gap', action='store_true', help='do not set negative gap hours to 0')
    p.add_argument('--keep-losses', action='store_true', help='leave T&D losses and transportation in the gap (pre-2026-12 behaviour)')
    p.add_argument('--file-format', choices=['csv', 'parquet'], default='csv', help='county profile file format')
    p.add_argument('--no-report', action='store_true', help='skip the summary report')
    p.add_argument('--plot-bas', nargs='*', default=['PJM', 'ERCO', 'CISO'], help='BAs for the weekly and component profile plots')
    p.add_argument('--upload-oedi', action='store_true', help='upload the outputs to the ComStock release folder on OEDI (dry run unless --execute)')
    p.add_argument('--execute', action='store_true', help='with --upload-oedi: write to S3 instead of a dry run')
    p.add_argument('--overwrite', action='store_true', help='with --upload-oedi: replace an existing gap model upload')
    p.add_argument('--aws-profile', default=None, help='AWS profile with write access to the OEDI bucket')
    return p.parse_args(argv)


def main(argv=None):
    a = parse_args(argv)
    gap_model = CommercialGap(
        truth_data_version=a.truth_data_version,
        reload_from_saved=a.reload,
        resstock_version=a.resstock_version,
        comstock_version=a.comstock_version,
        basis_lrd_name=a.basis_lrd_name,
        industrial_model=a.industrial_model,
        industrial_coefficients_path=a.industrial_coefficients,
        res_allocation_method='EIA',
        com_allocation_method='EIA',
        gap_allocation_method='CBECS',
        trim_negative_gap=not a.keep_negative_gap,
        remove_losses=not a.keep_losses)

    gap_model.write_outputs(file_format=a.file_format, report=not a.no_report, plot_bas=a.plot_bas)
    logger.info(f'Outputs in {gap_model.output_dir}')

    if a.upload_oedi:
        result = gap_model.upload_to_oedi(dry_run=not a.execute, aws_profile=a.aws_profile, overwrite=a.overwrite)
        logger.info(f"{'Uploaded' if result['uploaded'] else 'Dry run:'} {result['files']:,} files to {result['url']}")
    else:
        logger.info(f'Not uploaded. Upload target would be {oedi_gap_url(a.comstock_version)}')


if __name__ == "__main__":
    main()
