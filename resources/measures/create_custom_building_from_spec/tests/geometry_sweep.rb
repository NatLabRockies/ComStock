# ComStock™, Copyright (c) 2026 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.

# Builds every building form in geometry_cases.json through create_custom_building_from_spec's
# geometry stage and writes one CSV row per form. Too long for CI (about a second per form,
# 11,000 forms at the end aspect ratios); `rake "unit_tests:geometry_sweep[ends,8]"` runs it
# in shards. To run one shard directly:
#
#   ruby geometry_sweep.rb --aspect ends --shard 0/8 --output sweep_0.csv [--only large_hotel]
#
# Exits 1 if any form fails that is not in GeometryCases::KNOWN_FAILURES.

require 'benchmark'
require 'csv'
require 'minitest'
require 'optparse'
require_relative 'spec_measure_runner'
require_relative 'geometry_cases'

# Runs forms through the geometry stage; SpecMeasureRunner asserts on its argument setup.
class GeometrySweep
  include Minitest::Assertions
  include SpecMeasureRunner

  attr_accessor :assertions

  COLUMNS = ['building_type', 'subtype', 'area', 'stories', 'aspect_ratio', 'result', 'known_failure', 'seconds', 'spaces', 'floor_area_ft2',
             'target_ft2', 'first_error'].freeze

  def initialize
    @assertions = 0
  end

  # @return [Hash{String => Object}] the CSV row for one form
  def run(geometry_case, run_name)
    model = result = nil
    seconds = Benchmark.realtime do
      model, result, = run_spec_measure(run_name, form_datapoint_args(geometry_case.arguments), geometry_only: true, save: false)
    rescue StandardError => e
      result = e
    end
    row = { 'building_type' => geometry_case.building_type, 'subtype' => geometry_case.subtype, 'area' => geometry_case.area,
            'stories' => geometry_case.stories, 'aspect_ratio' => geometry_case.aspect_ratio,
            'known_failure' => GeometryCases::KNOWN_FAILURES.key?(geometry_case.key), 'seconds' => seconds.round(2),
            'target_ft2' => geometry_case.floor_area_ft2.round }
    if result.is_a?(Exception)
      row.merge('result' => 'Exception', 'first_error' => "#{result.class}: #{result.message}"[0, 300])
    else
      errors = result.errors.map(&:logMessage).reject { |m| m.include?('see previous errors') }
      built_ft2 = OpenStudio.convert(model.getBuilding.floorArea, 'm^2', 'ft^2').get
      outcome = result.value.valueName
      outcome = 'AreaMismatch' if outcome == 'Success' && (built_ft2 - geometry_case.floor_area_ft2).abs > geometry_case.floor_area_ft2 * 0.01
      row.merge('result' => outcome, 'spaces' => model.getSpaces.size, 'floor_area_ft2' => built_ft2.round, 'first_error' => errors.first.to_s[0, 300])
    end
  end
end

if $PROGRAM_NAME == __FILE__
  aspect = :ends
  shard = [0, 1]
  only = nil
  output = File.expand_path('output/geometry_sweep.csv', __dir__)
  OptionParser.new do |opts|
    opts.on('--aspect ends|all', ['ends', 'all']) { |v| aspect = v.to_sym }
    opts.on('--shard I/N', 'run every Nth form starting at I') { |v| shard = v.split('/').map { |x| Integer(x) } }
    opts.on('--only TEXT', 'only forms whose name contains TEXT') { |v| only = v }
    opts.on('--output PATH') { |v| output = v }
  end.parse!
  index, count = shard

  cases = GeometryCases.all(aspect: aspect).each_slice(count).filter_map { |slice| slice[index] }
  cases.select! { |c| c.name.include?(only) } if only
  FileUtils.mkdir_p(File.dirname(output))
  sweep = GeometrySweep.new
  unexpected = 0
  CSV.open(output, 'w', write_headers: true, headers: GeometrySweep::COLUMNS) do |csv|
    cases.each_with_index do |geometry_case, i|
      row = sweep.run(geometry_case, "geometry_sweep_shard_#{index}")
      csv << GeometrySweep::COLUMNS.map { |c| row[c] }
      csv.flush
      next if row['result'] == 'Success'

      unexpected += 1 unless row['known_failure']
      warn "[#{i + 1}/#{cases.size}] #{row['result']}: #{geometry_case.name}: #{row['first_error']}"
    end
  end
  warn "Shard #{index}/#{count}: #{cases.size} forms, #{unexpected} unexpected failure(s); #{output}"
  exit(unexpected.zero? ? 0 : 1)
end
