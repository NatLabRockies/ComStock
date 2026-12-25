# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.

# *******************************************************************************
# OpenStudio(R), Copyright (c) 2008-2020, Alliance for Sustainable Energy, LLC.
# All rights reserved.
# Redistribution and use in source and binary forms, with or without
# modification, are permitted provided that the following conditions are met:
#
# (1) Redistributions of source code must retain the above copyright notice,
# this list of conditions and the following disclaimer.
#
# (2) Redistributions in binary form must reproduce the above copyright notice,
# this list of conditions and the following disclaimer in the documentation
# and/or other materials provided with the distribution.
#
# (3) Neither the name of the copyright holder nor the names of any contributors
# may be used to endorse or promote products derived from this software without
# specific prior written permission from the respective party.
#
# (4) Other than as required in clauses (1) and (2), distributions in any form
# of modifications or other derivative works may not use the "OpenStudio"
# trademark, "OS", "os", or any other confusingly similar designation without
# specific prior written permission from Alliance for Sustainable Energy, LLC.
#
# THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDER(S) AND ANY CONTRIBUTORS
# "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO,
# THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
# ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER(S), ANY CONTRIBUTORS, THE
# UNITED STATES GOVERNMENT, OR THE UNITED STATES DEPARTMENT OF ENERGY, NOR ANY OF
# THEIR EMPLOYEES, BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
# EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT
# OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
# INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT,
# STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY
# OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
# *******************************************************************************

module MakePerformanceCurves
  # The catalog heat pumps at their rating point: 80.6 F dry bulb, 66.2 F wet bulb and 75 F water for cooling, and 68 F
  # dry bulb and 32 F water for heating. This file is the same in upgrade_hvac_packaged_gshp and
  # upgrade_hvac_console_gshp, which can run in one process.
  def catalog_heat_pump(data_set_name)
    {
      # 10 ton packaged unit: 30 gpm, 4000 cfm
      'Trane_10_ton_GWSC120E' => { tot_clg_cap_kbtuh: 124.4, sen_clg_cap_kbtuh: 100.9, clg_pow_kw: 6.16, htg_cap_kbtuh: 92.1, htg_pow_kw: 6.44, air_flow_cfm: 4000, water_flow_gpm: 30 },
      # 3 ton console unit: 9 gpm, 1200 cfm
      'Trane_3_ton_GWSC036H' => { tot_clg_cap_kbtuh: 45.9, sen_clg_cap_kbtuh: 35.6, clg_pow_kw: 2.22, htg_cap_kbtuh: 31.3, htg_pow_kw: 2.43, air_flow_cfm: 1200, water_flow_gpm: 9 }
    }.fetch(data_set_name)
  end

  # The performance of a water to air heat pump, as parts of an HVAC creator spec: the lookup tables for its curves
  # section, once for all units, and the keys of the coils that name them.
  #
  # @param data_set_name [String] name of the catalog heat pump
  # @yieldparam name [String] the name of a table
  # @yieldreturn [String] the name the table is to have in the model
  # @return [Hash] :curves, :cooling_coil and :heating_coil
  def catalog_performance(data_set_name)
    heat_pump = catalog_heat_pump(data_set_name)
    rated = {
      'tot_clg_cap' => heat_pump[:tot_clg_cap_kbtuh] * 0.29307107017222 * 1000,
      'sen_clg_cap' => heat_pump[:sen_clg_cap_kbtuh] * 0.29307107017222 * 1000,
      'clg_pow' => heat_pump[:clg_pow_kw] * 1000,
      'htg_cap' => heat_pump[:htg_cap_kbtuh] * 0.29307107017222 * 1000,
      'htg_pow' => heat_pump[:htg_pow_kw] * 1000
    }
    rated_flows = { 'vdot_air' => heat_pump[:air_flow_cfm] / 2118.88, 'vdot_water' => heat_pump[:water_flow_gpm] / 15_850.323 }
    names = rated.keys.to_h { |quantity| [quantity, yield("table_lookup_#{quantity}")] }
    {
      curves: rated.map { |quantity, value| { name: names[quantity], **catalog_table(data_set_name, quantity, value, rated_flows) } },
      cooling_coil: {
        rated_cop: rated['tot_clg_cap'] / rated['clg_pow'],
        rated_eat_db_c: (80.6 - 32) / 1.8, rated_eat_wb_c: (66.2 - 32) / 1.8, rated_ewt_c: (75 - 32) / 1.8,
        total_cap_curve: names['tot_clg_cap'], sens_cap_curve: names['sen_clg_cap'], power_curve: names['clg_pow']
      },
      heating_coil: {
        rated_cop: rated['htg_cap'] / rated['htg_pow'],
        rated_eat_db_c: (68 - 32) / 1.8, rated_ewt_c: 0.0,
        cap_curve: names['htg_cap'], power_curve: names['htg_pow']
      }
    }
  end

  # A lookup table of the catalog, normalized to the rating point. EnergyPlus looks these tables up at
  # (T + 273.15) / 283.15 and at flow / rated flow (Engineering Reference, single speed equation-fit model), so the axes
  # are built as those ratios from the Kelvin and m3/s data.
  def catalog_table(data_set_name, quantity, rated_value, rated_flows)
    rows = CSV.read("#{File.dirname(__FILE__)}/#{data_set_name}_#{quantity}.csv", headers: true, converters: :numeric)
    axes = { 'db' => 'Tdb [K]', 'wb' => 'Twb [K]', 'ewt' => 'Twat [K]', 'vdot_air' => 'Vdot air [m3/s]', 'vdot_water' => 'Vdot water [m3/s]' }
    axes.select! { |_, header| rows.headers.include?(header) }
    {
      type: 'TableLookup',
      normalization_divisor: rated_value,
      output_unit_type: quantity.end_with?('cap') ? 'Capacity' : 'Power',
      independent_variables: axes.map do |axis, header|
        { name: "#{quantity}_#{axis}_var", values: rows[header].uniq.sort.map { |value| value / rated_flows.fetch(axis, 283.15) },
          interpolation: 'Cubic', extrapolation: 'Constant', unit_type: 'Dimensionless' }
      end,
      output_values: rows[rows.headers.last]
    }
  end
end
