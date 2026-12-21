# ComStock™, Copyright (c) 2026 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.

# End-to-end tests: one ComStock building of each type built from an empty model, the way a
# datapoint is. These replace the create_bar_from_building_type_ratios and
# create_typical_building_from_model tests, which ran on prototype models and the
# 'standards'/'prototype' path that production no longer takes.

require_relative '../../../../test/helpers/minitest_helper'
require_relative 'spec_measure_runner'

class CreateCustomBuildingFromSpecBuildingTypesTest < Minitest::Test
  include SpecMeasureRunner

  # building type => [total floor area ft2, stories above grade], sized near the middle of
  # what ComStock samples for the type
  BUILDING_TYPES = {
    'FullServiceRestaurant' => [5_500, 1],
    'HighriseApartment' => [80_000, 8],
    'Hospital' => [120_000, 4],
    'LargeHotel' => [120_000, 6],
    'LargeOffice' => [200_000, 8],
    'MediumOffice' => [50_000, 3],
    'MidriseApartment' => [30_000, 4],
    'Outpatient' => [40_000, 2],
    'PrimarySchool' => [60_000, 1],
    'QuickServiceRestaurant' => [2_500, 1],
    'RetailStandalone' => [25_000, 1],
    'RetailStripmall' => [20_000, 1],
    'SecondarySchool' => [150_000, 2],
    'SmallHotel' => [40_000, 4],
    'SmallOffice' => [5_000, 1],
    'SuperMarket' => [45_000, 1],
    'Warehouse' => [50_000, 1]
  }.freeze

  # Checks every built building must pass.
  def assert_valid_building(model, result, target_area_ft2)
    assert_equal('Success', result.value.valueName, result.errors.map(&:logMessage).join("\n"))
    assert_empty(result.errors.map(&:logMessage))

    # the bar is built to the sampled floor area
    area_ft2 = OpenStudio.convert(model.getBuilding.floorArea, 'm^2', 'ft^2').get
    assert_in_delta(target_area_ft2, area_ft2, target_area_ft2 * 0.01, 'building floor area should match the sampled area')

    # every space carries an all-level space type, which the typical load path keys on
    model.getSpaces.each do |space|
      assert(space.spaceType.is_initialized, "#{space.name} has no space type")
      assert(space.spaceType.get.standardsSpaceType.is_initialized, "#{space.spaceType.get.name} has no standards space type")
    end

    # a thermostat missing a setpoint schedule is an EnergyPlus fatal
    model.getThermostatSetpointDualSetpoints.each do |tstat|
      assert(tstat.heatingSetpointTemperatureSchedule.is_initialized, "#{tstat.name} has no heating setpoint schedule")
      assert(tstat.coolingSetpointTemperatureSchedule.is_initialized, "#{tstat.name} has no cooling setpoint schedule")
    end
    assert_operator(model.getBuilding.conditionedFloorArea.get, :>, 0.0, 'building should have conditioned floor area')

    # the model must translate to EnergyPlus cleanly
    translator = OpenStudio::EnergyPlus::ForwardTranslator.new
    translator.translateModel(model)
    translation_errors = translator.errors.map(&:logMessage)
    assert_empty(translation_errors, "forward translation errors:\n#{translation_errors.join("\n")}")
  end

  def build_and_check(test_name, args)
    model, result, = run_spec_measure(test_name, args)
    assert_valid_building(model, result, args['total_bldg_floor_area'])
    model
  end

  BUILDING_TYPES.each do |building_type, (area_ft2, stories)|
    define_method("test_#{building_type.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase}") do
      build_and_check(__method__, base_datapoint_args(building_type, area_ft2, stories))
    end
  end

  # sampled subtypes that change the space type mix
  def test_large_office_datacenter_subtype
    args = base_datapoint_args('LargeOffice', 200_000, 8)
    args['bldg_subtype_a'] = 'largeoffice_datacenter'
    build_and_check(__method__, args)
  end

  def test_warehouse_bulk_subtype
    args = base_datapoint_args('Warehouse', 50_000, 1)
    args['bldg_subtype_a'] = 'warehouse_bulk40'
    build_and_check(__method__, args)
  end

  # mixed buildings as options_lookup builds them: a medium office with a data center and a
  # strip mall with restaurants
  def test_medium_office_with_datacenter
    args = base_datapoint_args('MediumOffice', 50_000, 3)
    args.merge!('bldg_type_b' => 'LargeOffice', 'bldg_subtype_b' => 'largeoffice_datacenteronly', 'bldg_type_b_fract_bldg_area' => 0.02)
    build_and_check(__method__, args)
  end

  def test_strip_mall_with_restaurants
    args = base_datapoint_args('RetailStripmall', 20_000, 1)
    args.merge!('bldg_type_b' => 'FullServiceRestaurant', 'bldg_subtype_b' => 'NA', 'bldg_type_b_fract_bldg_area' => 0.2)
    build_and_check(__method__, args)
  end

  # older vintages, including a California DEER building on a CEC climate zone
  def test_small_office_doe_ref_pre_1980
    args = base_datapoint_args('SmallOffice', 5_000, 1)
    args['template'] = 'ComStock DOE Ref Pre-1980'
    build_and_check(__method__, args)
  end

  def test_small_office_deer_pre_1975
    args = base_datapoint_args('SmallOffice', 5_000, 1, weather: :los_angeles)
    args['template'] = 'ComStock DEER Pre-1975'
    args['climate_zone'] = 'CEC T24-CEC9'
    build_and_check(__method__, args)
  end

  # a partial top story over a basement on an elongated bar: the geometry that made surface
  # intersection lose area in the retired create_bar tests
  def test_partial_top_story_with_basement
    args = base_datapoint_args('SecondarySchool', 100_000, 3.5)
    args['num_stories_below_grade'] = 1
    args['ns_to_ew_ratio'] = 3.0
    build_and_check(__method__, args)
  end

  # party walls and rotation reach the spec's form section
  def test_party_walls_and_rotation
    args = base_datapoint_args('RetailStripmall', 20_000, 1)
    args['party_wall_fraction'] = 0.5
    args['building_rotation'] = 45.0
    model = build_and_check(__method__, args)
    adiabatic = model.getSurfaces.count { |s| s.outsideBoundaryCondition == 'Adiabatic' && s.surfaceType == 'Wall' }
    assert_operator(adiabatic, :>, 0, 'party walls should be adiabatic exterior walls')
    assert_in_delta(45.0, model.getBuilding.northAxis.abs, 0.01)
  end
end
