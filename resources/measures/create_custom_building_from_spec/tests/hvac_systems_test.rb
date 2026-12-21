# ComStock™, Copyright (c) 2026 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.

# End-to-end HVAC tests: a small office built through the spec with each ComStock HVAC system
# type, simulated for a year, and checked for occupied unmet hours. Moved here from the retired
# create_typical_building_from_model test_hvac.rb, which added the systems to a prototype model
# on the 'standards'/'prototype' path; this builds the building the way a datapoint does.

require_relative '../../../../test/helpers/minitest_helper'
require_relative 'spec_measure_runner'

class CreateCustomBuildingFromSpecHvacSystemsTest < Minitest::Test
  include SpecMeasureRunner

  # [system_type, allowable occupied unmet heating hours, allowable occupied unmet cooling hours]
  HVAC_SYSTEMS = [
    ['Baseboard district hot water', 600, 8760],
    ['Baseboard electric', 600, 8760],
    ['Baseboard gas boiler', 600, 8760],
    ['Direct evap coolers with baseboard district hot water', 600, 600],
    ['Direct evap coolers with baseboard electric', 600, 600],
    ['Direct evap coolers with baseboard gas boiler', 600, 600],
    ['Direct evap coolers with no heat', 8760, 600],
    ['Direct evap coolers with gas unit heaters', 600, 600],
    ['Fan coil chiller with boiler', 600, 600],
    ['Fan coil chiller with central air source heat pump', 600, 600],
    ['Fan coil chiller with district hot water', 600, 600],
    ['Fan coil chiller with baseboard electric', 600, 600],
    ['Fan coil chiller with gas unit heaters', 600, 600],
    ['Fan coil chiller with no heat', 8760, 600],
    ['Fan coil district chilled water with district hot water', 600, 600],
    ['Fan coil district chilled water with baseboard electric', 600, 600],
    ['Fan coil district chilled water with gas unit heaters', 600, 600],
    ['Fan coil district chilled water with no heat', 8760, 600],
    ['Forced air furnace', 600, 8760],
    ['Gas unit heaters', 600, 8760],
    ['PTAC with gas boiler', 600, 600],
    ['PTAC with gas coil', 600, 600],
    ['PTAC with baseboard electric', 600, 600],
    ['PTAC with no heat', 8760, 600],
    ['PTAC with district hot water', 600, 600],
    ['PTHP', 600, 600],
    ['PSZ-AC with baseboard electric', 600, 600],
    ['PSZ-AC with gas coil', 600, 600],
    ['PSZ-AC with district hot water', 600, 600],
    ['PSZ-AC with no heat', 8760, 600],
    ['PSZ-HP', 600, 600],
    ['PVAV with gas boiler reheat', 600, 600],
    ['PVAV with PFP boxes', 600, 600],
    ['Residential AC with baseboard electric', 600, 600],
    ['Residential AC with baseboard gas boiler', 600, 600],
    ['Residential AC with no heat', 8760, 600],
    ['Residential heat pump', 600, 600],
    ['Residential heat pump with no cooling', 600, 8760],
    ['Residential forced air furnace', 600, 8760], # heating only
    ['VAV chiller with gas boiler reheat', 600, 600],
    ['VAV chiller with central air source heat pump reheat', 600, 600],
    ['VAV chiller with district hot water reheat', 600, 600],
    ['VAV chiller with PFP boxes', 600, 600],
    ['VAV chiller with gas coil reheat', 600, 600],
    ['Window AC with baseboard electric', 600, 600],
    ['Window AC with baseboard gas boiler', 600, 600],
    ['Window AC with baseboard central air source heat pump', 600, 600],
    ['Window AC with baseboard district hot water', 600, 600],
    ['Window AC with forced air furnace', 600, 600],
    ['Window AC with unit heaters', 600, 600],
    ['Window AC with no heat', 8760, 600]
  ].freeze

  HVAC_SYSTEMS.each do |system_type, allowable_htg_unmet_hrs, allowable_clg_unmet_hrs|
    define_method("test_#{system_type.downcase.gsub(/[^a-z0-9]+/, '_').chomp('_')}") do
      args = base_datapoint_args('SmallOffice', 5_000, 1, weather: :los_angeles)
      args['system_type'] = system_type
      # loads that do not bear on the HVAC system, left out to keep the annual runs short
      args['add_elevators'] = false
      args['add_internal_mass'] = false
      args['add_exhaust'] = false
      args['add_exterior_lights'] = false
      args['add_swh'] = false

      model, result, run_dir = run_spec_measure(__method__, args)
      assert_equal('Success', result.value.valueName, result.errors.map(&:logMessage).join("\n"))
      assert_operator(model.getBuilding.conditionedFloorArea.get, :>, 0.0, "#{system_type} has no conditioned area")

      std = Standard.build('90.1-2013')
      assert(std.model_run_simulation_and_log_errors(model, File.join(run_dir, 'AR')), "#{system_type} annual run failed")

      unmet_htg_hrs = OpenstudioStandards::SqlFile.model_get_annual_occupied_unmet_heating_hours(model)
      unmet_clg_hrs = OpenstudioStandards::SqlFile.model_get_annual_occupied_unmet_cooling_hours(model)
      puts "#{system_type}: #{unmet_htg_hrs} occupied unmet heating hours, #{unmet_clg_hrs} occupied unmet cooling hours"
      refute_nil(unmet_htg_hrs, "could not read unmet heating hours for #{system_type}")
      refute_nil(unmet_clg_hrs, "could not read unmet cooling hours for #{system_type}")
      assert_operator(unmet_htg_hrs, :<=, allowable_htg_unmet_hrs, "#{system_type} occupied unmet heating hours")
      assert_operator(unmet_clg_hrs, :<=, allowable_clg_unmet_hrs, "#{system_type} occupied unmet cooling hours")
    end
  end
end
