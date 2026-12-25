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
  # The catalog heat pumps, at their rating point
  HEAT_PUMPS = {
    'cooling' => {
      data_set: 'Carrier_30WG_90kW_clg_extended',
      prefix: 'clg',
      capacity_w: 94.1 * 1000,
      eir: 0.21505, # 5K delta
      source_flow_m3s: 0.00443, # 5 K delta T on both sides at the rated point
      eir_fplr: [0.5203969, -0.77759, 1.255394]
    },
    'heating' => {
      data_set: 'Carrier_61WG_Glycol_90kW_htg_extended',
      prefix: 'htg',
      capacity_w: 86.7 * 1000,
      eir: 0.23419,
      load_flow_m3s: 0.0042,
      eir_fplr: [1.25, -0.25, 0.0]
    }
  }.freeze

  # Source side flow of the heating heat pump at its rating point: the evaporator takes the heating output less the
  # compressor power, at the catalog's 3 K across it
  def rated_heating_source_flow(heat_pump)
    cp_water = 4184 # J/kgK
    cp_glycol = 2294 # J/kgK at 0 C
    htg_cond_delta_t = 5 # K
    htg_evap_delta_t = 3 # K
    density_water = 997 # kg/m3
    density_glycol = 1115 # kg/m3
    glycol_fraction = 0.3
    density_evap = ((1 - glycol_fraction) * density_water) + (glycol_fraction * density_glycol)
    cp_evap = ((1 - glycol_fraction) * cp_water) + (glycol_fraction * cp_glycol)
    (heat_pump[:load_flow_m3s] * density_water * cp_water * htg_cond_delta_t) * (1 - heat_pump[:eir]) /
      (density_evap * cp_evap * htg_evap_delta_t)
  end

  # The performance of a water to water heat pump of a capacity, as keys of its HVAC creator spec.
  # The catalog stops at 25 C source water for cooling and 0 C for heating; the _extended files add the points in
  # between (COP from a fit in lift over the catalog points, capped at the catalog's best; capacity from each row's
  # slope), where the loop actually runs.
  #
  # @param mode [String] 'heating' or 'cooling'
  # @param capacity_w [Float] reference capacity
  # @return [Hash]
  def heat_pump_performance(mode, capacity_w)
    heat_pump = HEAT_PUMPS[mode]
    rated_source_flow = heat_pump[:source_flow_m3s] || rated_heating_source_flow(heat_pump)
    {
      capacity_w: capacity_w,
      cop: 1 / heat_pump[:eir],
      # catalog source flow scaled to this heat pump; autosizing used the condenser loop's 11 K OpenStudio default
      source_flow_m3s: capacity_w * rated_source_flow / heat_pump[:capacity_w],
      # variable flow to match the loop's variable speed pump; with ConstantFlow EnergyPlus set the source outlet
      # temperature for a different flow than the loop carried, adding heat that is not there (85 MWh/yr in a small hotel)
      flow_mode: 'VariableSpeedPumping',
      cap_ft: performance_table(heat_pump, 'cap', 'Cap [W]', 'Capacity', heat_pump[:capacity_w]),
      eir_ft: performance_table(heat_pump, 'eir', 'EIR', 'Dimensionless', heat_pump[:eir]),
      eir_fplr: { name: 'HPWH-EIR-PLR', type: 'Quadratic', coefficients: heat_pump[:eir_fplr] }
    }
  end

  # A lookup table over load side leaving and source side entering temperature, normalized to the rating point
  def performance_table(heat_pump, quantity, column, unit_type, divisor)
    rows = CSV.read("#{File.dirname(__FILE__)}/#{heat_pump[:data_set]}.csv", headers: true, converters: :numeric)
    curve = "#{heat_pump[:prefix]}_#{quantity}"
    axes = { 'load_lwt' => 'Load LWT [C]', 'source_ewt' => 'Source EWT [C]' }
    {
      name: "table_lookup_#{curve}",
      type: 'TableLookup',
      normalization_divisor: divisor,
      output_unit_type: unit_type,
      independent_variables: axes.map do |axis, header|
        { name: "#{curve}_#{axis}", values: rows[header].uniq.sort, interpolation: 'Cubic', extrapolation: 'Constant', unit_type: 'Temperature' }
      end,
      output_values: rows["#{heat_pump[:prefix].capitalize} #{column}"]
    }
  end
end
