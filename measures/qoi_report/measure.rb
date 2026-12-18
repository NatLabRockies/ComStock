# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.

# *******************************************************************************
# OpenStudio(R), Copyright (c) 2008-2018, Alliance for Sustainable Energy, LLC.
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

# require all .rb files in resources folder
Dir["#{File.dirname(__FILE__)}/resources/*.rb"].sort.each { |file| require file }

require 'date'

# start the measure
class QOIReport < OpenStudio::Measure::ReportingMeasure
  # Values calculated from EnergyPlus results differ in their last digits between otherwise identical runs,
  # likely because floating-point math differs between CPUs. Registering them with this many significant
  # digits keeps results the same on every run. Daily peaks come from single timesteps, so they drift more
  # (up to about 1e-9 relative) than averages and totals (below 1e-11). Peak timing hours do not drift.
  DAILY_PEAK_SIGNIFICANT_DIGITS = 4
  SIGNIFICANT_DIGITS = 6

  # Rounds a Float to a number of significant digits; returns any other value, and zero, NaN and infinite
  # values, unchanged.
  #
  # @param value [Object] value to round
  # @param digits [Integer] significant digits to keep
  # @return [Object] the rounded Float, or value unchanged
  def round_to_significant_digits(value, digits)
    return value unless value.is_a?(Float) && value.finite? && !value.zero?

    value.round(digits - 1 - Math.log10(value.abs).floor).to_f
  end

  # human readable name
  def name
    'QOI Report'
  end

  # human readable description
  def description
    'Reports uncertainty quantification quantities of interest.'
  end

  # define the arguments that the user will input
  def arguments(model = nil)
    args = OpenStudio::Measure::OSArgumentVector.new

    # make an argument for the grid region
    grid_region_chs = OpenStudio::StringVector.new
    grid_regions.each { |grid_region| grid_region_chs << grid_region }
    grid_region_chs << 'Lookup from model'
    grid_region = OpenStudio::Measure::OSArgument.makeChoiceArgument('grid_region', grid_region_chs, true)
    grid_region.setDisplayName('Grid Region')
    grid_region.setDescription('Cambium electric grid region, or eGrid region for Alaska and Hawaii')
    grid_region.setDefaultValue('Lookup from model')
    args << grid_region

    return args
  end

  # return a vector of IdfObject's to request EnergyPlus objects needed by the run method
  # Warning: Do not change the name of this method to be snake_case. The method must be lowerCamelCase.
  def energyPlusOutputRequests(runner, user_arguments)
    super(runner, user_arguments)

    # use the built-in error checking
    return result unless runner.validateUserArguments(arguments, user_arguments)

    result = OpenStudio::IdfObjectVector.new

    result << OpenStudio::IdfObject.load('Output:Meter,ElectricityPurchased:Facility,hourly;').get
    result << OpenStudio::IdfObject.load('Output:Variable,*,Site Outdoor Air Drybulb Temperature,Hourly;').get

    result
  end

  # TODO: describe what grid_regions does.
  #
  # @return [TODO] TODO
  def grid_regions
    grid_regions = [
      'AZNMc',
      'AKGD',
      'AKMS',
      'CAMXc',
      'ERCTc',
      'FRCCc',
      'HIMS',
      'HIOA',
      'MROEc',
      'MROWc',
      'NEWEc',
      'NWPPc',
      'NYSTc',
      'RFCEc',
      'RFCMc',
      'RFCWc',
      'RMPAc',
      'SPNOc',
      'SPSOc',
      'SRMVc',
      'SRMWc',
      'SRSOc',
      'SRTVc',
      'SRVCc'
    ]
    return grid_regions
  end

  # TODO: describe what seasons does.
  #
  # @return [TODO] TODO
  def seasons
    return {
      'winter' => [-1e9, 55],
      'summer' => [70, 1e9],
      'shoulder' => [55, 70],
      'nonwinter' => [55, 1e9],
      'all' => [-1e9, 1e9]
    }
  end

  # TODO: describe what months does.
  #
  # @return [TODO] TODO
  def months
    {
      'jan' => 1,
      'feb' => 2,
      'mar' => 3,
      'apr' => 4,
      'may' => 5,
      'jun' => 6,
      'jul' => 7,
      'aug' => 8,
      'sep' => 9,
      'oct' => 10,
      'nov' => 11,
      'dec' => 12
    }
  end

  # TODO: describe what average_daily_base_magnitude_by_season does.
  #
  # @return [TODO] TODO
  def average_daily_base_magnitude_by_season
    output_names = []
    seasons.each do |season, _temperature_range|
      output_names << "average_minimum_daily_use_#{season}_kw"
    end
    output_names
  end

  # TODO: describe what average_daily_peak_magnitude_by_season does.
  #
  # @return [TODO] TODO
  def average_daily_peak_magnitude_by_season
    output_names = []
    seasons.each do |season, _temperature_range|
      output_names << "average_maximum_daily_use_#{season}_kw"
    end
    output_names
  end

  # TODO: describe what average_daily_peak_timing_by_season does.
  #
  # @return [TODO] TODO
  def average_daily_peak_timing_by_season
    output_names = []
    seasons.each do |season, _temperature_range|
      output_names << "average_maximum_daily_timing_#{season}_hour"
    end
    output_names
  end

  # TODO: describe what top_ten_daily_seasonal_peak_magnitude_by_season does.
  #
  # @return [TODO] TODO
  def top_ten_daily_seasonal_peak_magnitude_by_season
    output_names = []
    seasons.each do |season, _temperature_range|
      output_names << "average_of_top_ten_highest_peaks_use_#{season}_kw"
    end
    output_names
  end

  # TODO: describe what top_ten_seasonal_timing_of_peak_by_season does.
  #
  # @return [TODO] TODO
  def top_ten_seasonal_timing_of_peak_by_season
    output_names = []
    seasons.each do |season, _temperature_range|
      output_names << "average_of_top_ten_highest_peaks_timing_#{season}_hour"
    end
    output_names
  end

  # TODO: describe what min_daily_peak_by_month does.
  #
  # @return [TODO] TODO
  def min_daily_peak_by_month
    output_names = []
    months.each do |month, _month_val|
      output_names << "minimum_daily_peak_#{month}_kw"
    end
    output_names
  end

  # TODO: describe what q1_daily_peak_by_month does.
  #
  # @return [TODO] TODO
  def q1_daily_peak_by_month
    output_names = []
    months.each do |month, _month_val|
      output_names << "q1_daily_peak_#{month}_kw"
    end
    output_names
  end

  # TODO: describe what med_daily_peak_by_month does.
  #
  # @return [TODO] TODO
  def med_daily_peak_by_month
    output_names = []
    months.each do |month, _month_val|
      output_names << "median_daily_peak_#{month}_kw"
    end
    output_names
  end

  # TODO: describe what q3_daily_peak_by_month does.
  #
  # @return [TODO] TODO
  def q3_daily_peak_by_month
    output_names = []
    months.each do |month, _month_val|
      output_names << "q3_daily_peak_#{month}_kw"
    end
    output_names
  end

  # TODO: describe what max_daily_peak_by_month does.
  #
  # @return [TODO] TODO
  def max_daily_peak_by_month
    output_names = []
    months.each do |month, _month_val|
      output_names << "maximum_daily_peak_#{month}_kw"
    end
    output_names
  end

  # TODO: describe what mean_daily_peak_by_month does.
  #
  # @return [TODO] TODO
  def mean_daily_peak_by_month
    output_names = []
    months.each do |month, _month_val|
      output_names << "mean_daily_peak_#{month}_kw"
    end
    output_names
  end

  # TODO: describe what mean_daily_peak_grid_window_by_month does.
  #
  # @return [TODO] TODO
  def mean_daily_peak_grid_window_by_month
    output_names = []
    months.each do |month, _month_val|
      output_names << "mean_daily_peak_grid_window_#{month}_kw"
    end
    output_names
  end

  # TODO: describe what mean_daily_peak_grid_peak_by_month does.
  #
  # @return [TODO] TODO
  def mean_daily_peak_grid_peak_by_month
    output_names = []
    months.each do |month, _month_val|
      output_names << "mean_daily_peak_grid_peak_#{month}_kw"
    end
    output_names
  end

  # TODO: describe what med_daily_peak_timing_by_month does.
  #
  # @return [TODO] TODO
  def med_daily_peak_timing_by_month
    output_names = []
    months.each do |month, _month_val|
      output_names << "median_daily_peak_timing_#{month}_hour"
    end
    output_names
  end

  # TODO: describe what total_electricity_by_month does.
  #
  # @return [TODO] TODO
  def total_electricity_by_month
    output_names = []
    months.each do |month, _month_val|
      output_names << "total_electricity_use_#{month}_kwh"
    end
    output_names
  end

  # TODO: describe what outputs does.
  #
  # @return [TODO] TODO
  def outputs
    output_names = []
    output_names += average_daily_base_magnitude_by_season
    output_names += average_daily_peak_magnitude_by_season
    output_names += average_daily_peak_timing_by_season
    output_names += top_ten_daily_seasonal_peak_magnitude_by_season
    output_names += top_ten_seasonal_timing_of_peak_by_season
    output_names += min_daily_peak_by_month
    output_names += q1_daily_peak_by_month
    output_names += med_daily_peak_by_month
    output_names += q3_daily_peak_by_month
    output_names += max_daily_peak_by_month
    output_names += mean_daily_peak_by_month
    output_names += mean_daily_peak_grid_window_by_month
    output_names += mean_daily_peak_grid_peak_by_month
    output_names += med_daily_peak_timing_by_month
    output_names += total_electricity_by_month

    result = OpenStudio::Measure::OSOutputVector.new
    output_names.each do |output|
      result << OpenStudio::Measure::OSOutput.makeDoubleOutput(output)
    end

    result
  end

  # define what happens when the measure is run
  def run(runner, user_arguments)
    super(runner, user_arguments)

    # use the built-in error checking
    if !runner.validateUserArguments(arguments, user_arguments)
      return false
    end

    grid_region = runner.getStringArgumentValue('grid_region', user_arguments)

    # get the last model and sql file
    model = runner.lastOpenStudioModel
    if model.empty?
      runner.registerError('Cannot find last model.')
      return false
    end
    model = model.get

    sql_file = runner.lastEnergyPlusSqlFile
    if sql_file.empty?
      runner.registerError('Cannot find last sql file.')
      return false
    end
    sql_file = sql_file.get
    model.setSqlFile(sql_file)

    ann_env_pd = nil
    sql_file.availableEnvPeriods.each do |env_pd|
      env_type = sql_file.environmentType(env_pd)
      next unless env_type.is_initialized

      ann_env_pd = env_pd if env_type.get == OpenStudio::EnvironmentType.new('WeatherRunPeriod')
    end
    if ann_env_pd == false
      runner.registerError("Can't find a weather runperiod, make sure you ran an annual simulation, not just the design days.")
      return false
    end

    # set cambium grid regions
    grid_region_intialized = false
    if grid_region == 'Lookup from model'
      grid_region = model.getBuilding.additionalProperties.getFeatureAsString('grid_region')
      unless grid_region.is_initialized
        runner.registerWarning('Unable to find grid region in model building additional properties.')
      end
      grid_region = grid_region.get
      runner.registerInfo("Using grid region #{grid_region} from model building additional properties.")
      grid_region_intialized = true
    else
      # set grid region
      model.getBuilding.additionalProperties.setFeature('grid_region', args['grid_region'])
      runner.registerInfo("Set '#{args['grid_region']}' as the grid_region in the building additional properties.")
      grid_region_intialized = true
    end

    if ['AKMS', 'AKGD', 'HIMS', 'HIOA'].include? grid_region
      runner.registerWarning("Grid region '#{grid_region}' is not available in Cambium data.")
      grid_region_intialized = false
    end

    unless grid_region_intialized
      runner.registerWarning('Grid region is data is not available. Unable to calculate daily grid peak by month statistics.')
    end

    # get timeseries results for the year
    env_period_ix_query = "SELECT EnvironmentPeriodIndex FROM EnvironmentPeriods WHERE EnvironmentName='#{ann_env_pd}'"
    env_period_ix = sql_file.execAndReturnFirstInt(env_period_ix_query).get
    timeseries = { 'temperature' => [], 'total_site_electricity_kw' => [] }

    # Get temperature values
    # Initialize timeseries hash
    temperature_query = "SELECT VariableValue FROM ReportVariableData WHERE ReportVariableDataDictionaryIndex IN (SELECT ReportVariableDataDictionaryIndex FROM ReportVariableDataDictionary WHERE VariableType='Avg' AND VariableName IN ('Site Outdoor Air Drybulb Temperature') AND ReportingFrequency='Hourly' AND VariableUnits='C') AND TimeIndex IN (SELECT TimeIndex FROM Time WHERE EnvironmentPeriodIndex='#{env_period_ix}')"
    unless sql_file.execAndReturnVectorOfDouble(temperature_query).get.empty?
      temperatures = sql_file.execAndReturnVectorOfDouble(temperature_query).get
      temperatures.each do |val|
        timeseries['temperature'] << OpenStudio.convert(val, 'C', 'F').get
      end
    end

    # Get electricity values
    electricity_query = "SELECT VariableValue FROM ReportMeterData WHERE ReportMeterDataDictionaryIndex IN (SELECT ReportMeterDataDictionaryIndex FROM ReportMeterDataDictionary WHERE VariableTYpe='Sum' AND VariableName='ElectricityPurchased:Facility' AND ReportingFrequency='Hourly' AND VariableUnits='J') AND TimeIndex IN (SELECT TimeIndex FROM Time WHERE EnvironmentPeriodIndex='#{env_period_ix}')"
    unless sql_file.execAndReturnVectorOfDouble(electricity_query).get.empty?
      values = sql_file.execAndReturnVectorOfDouble(electricity_query).get
      values.each do |val|
        timeseries['total_site_electricity_kw'] << OpenStudio.convert(val, 'J', 'kWh').get # hourly data
      end
    end

    seasons.each do |season, temperature_range|
      # Average daily base magnitude (by season) (3)
      report_sim_output(runner, "average_minimum_daily_use_#{season}_kw",
                        average_daily_use(timeseries, temperature_range, 'min'), '', '',
                        significant_digits: SIGNIFICANT_DIGITS)

      # Average daily peak magnitude (by season) (3)
      report_sim_output(runner, "average_maximum_daily_use_#{season}_kw",
                        average_daily_use(timeseries, temperature_range, 'max'), '', '',
                        significant_digits: SIGNIFICANT_DIGITS)

      # Average daily peak timing (by season) (3)
      report_sim_output(runner, "average_maximum_daily_timing_#{season}_hour",
                        average_daily_timing(timeseries, temperature_range, 'max'), '', '')

      # Top 10 daily seasonal peak magnitude (2)
      report_sim_output(runner, "average_of_top_ten_highest_peaks_use_#{season}_kw",
                        average_daily_use(timeseries, temperature_range, 'max', 10), '', '',
                        significant_digits: SIGNIFICANT_DIGITS)

      # Top 10 seasonal timing of peak (2)
      report_sim_output(runner, "average_of_top_ten_highest_peaks_timing_#{season}_hour",
                        average_daily_timing(timeseries, temperature_range, 'max', 10), '', '')
    end

    months.each do |month, month_val|
      # Daily peak minimum by month (12)
      report_sim_output(runner, "minimum_daily_peak_#{month}_kw",
                        daily_peak_stats_by_month(timeseries, month_val, 'min'), '', '',
                        significant_digits: DAILY_PEAK_SIGNIFICANT_DIGITS)

      # Daily peak first quartile (25%) by month (12)
      report_sim_output(runner, "q1_daily_peak_#{month}_kw", daily_peak_stats_by_month(timeseries, month_val, 'q1'),
                        '', '', significant_digits: DAILY_PEAK_SIGNIFICANT_DIGITS)

      # Daily peak median by month (12)
      report_sim_output(runner, "median_daily_peak_#{month}_kw",
                        daily_peak_stats_by_month(timeseries, month_val, 'med'), '', '',
                        significant_digits: DAILY_PEAK_SIGNIFICANT_DIGITS)

      # Daily peak third quartile (75%) by month (12)
      report_sim_output(runner, "q3_daily_peak_#{month}_kw", daily_peak_stats_by_month(timeseries, month_val, 'q3'),
                        '', '', significant_digits: DAILY_PEAK_SIGNIFICANT_DIGITS)

      # Daily peak maximum by month (12)
      report_sim_output(runner, "maximum_daily_peak_#{month}_kw",
                        daily_peak_stats_by_month(timeseries, month_val, 'max'), '', '',
                        significant_digits: DAILY_PEAK_SIGNIFICANT_DIGITS)

      # Daily peak average by month (12)
      report_sim_output(runner, "mean_daily_peak_#{month}_kw",
                        daily_peak_stats_by_month(timeseries, month_val, 'mean'), '', '',
                        significant_digits: DAILY_PEAK_SIGNIFICANT_DIGITS)

      if grid_region_intialized
        # Daily peak average during grid peak window by month (12)
        report_sim_output(runner,
                          "mean_daily_peak_grid_window_#{month}_kw",
                          daily_peak_stats_on_grid_peak_by_month(model, 4, timeseries, month_val, 'mean'),
                          '',
                          '',
                          significant_digits: SIGNIFICANT_DIGITS)

        # Daily peak average on grid peak by month (12)
        report_sim_output(runner,
                          "mean_daily_peak_grid_peak_#{month}_kw",
                          daily_peak_stats_on_grid_peak_by_month(model, 1, timeseries, month_val, 'mean'),
                          '',
                          '',
                          significant_digits: SIGNIFICANT_DIGITS)
      end

      # Daily peak timing median by month (12)
      report_sim_output(runner, "median_daily_peak_timing_#{month}_hour",
                        daily_peak_timing_stats_by_month(timeseries, month_val, 'med'), '', '')

      # Energy by month (12)
      report_sim_output(runner, "total_electricity_use_#{month}_kwh", monthly_energy(timeseries, month_val, 'total'),
                        '', '',
                        significant_digits: SIGNIFICANT_DIGITS)
    end

    sql_file.close

    true
  end

  # TODO: describe what average_daily_use does.
  #
  # @param timeseries [TODO] TODO
  # @param temperature_range [TODO] TODO
  # @param min_or_max [TODO] TODO
  # @param top [TODO] TODO
  # @return [TODO] TODO
  def average_daily_use(timeseries, temperature_range, min_or_max, top = 'all')
    daily_vals = []
    timeseries['total_site_electricity_kw'].each_slice(24).with_index do |kws, i|
      temps = timeseries['temperature'][(24 * i)...((24 * i) + 24)]
      avg_temp = temps.inject { |sum, el| sum + el }.to_f / temps.size
      if (avg_temp > temperature_range[0]) && (avg_temp < temperature_range[1]) # day is in this season
        if min_or_max == 'min'
          daily_vals << kws.min
        elsif min_or_max == 'max'
          daily_vals << kws.max
        end
      end
    end
    return nil if daily_vals.empty?

    top = if top == 'all'
            daily_vals.length
          else
            [top, daily_vals.length].min # don't try to access indexes that don't exist
          end

    daily_vals = daily_vals.sort.reverse
    daily_vals = daily_vals[0..top]
    daily_vals.inject { |sum, el| sum + el }.to_f / daily_vals.size
  end

  # TODO: describe what average_daily_timing does.
  #
  # @param timeseries [TODO] TODO
  # @param temperature_range [TODO] TODO
  # @param min_or_max [TODO] TODO
  # @param top [TODO] TODO
  # @return [TODO] TODO
  def average_daily_timing(timeseries, temperature_range, min_or_max, top = 'all')
    daily_vals = { 'hour' => [], 'use' => [] }
    timeseries['total_site_electricity_kw'].each_slice(24).with_index do |kws, i|
      temps = timeseries['temperature'][(24 * i)...((24 * i) + 24)]
      avg_temp = temps.inject { |sum, el| sum + el }.to_f / temps.size
      if (avg_temp > temperature_range[0]) && (avg_temp < temperature_range[1]) # day is in this season
        if min_or_max == 'min'
          hour = kws.index(kws.min)
          daily_vals['hour'] << hour
          daily_vals['use'] << kws.min
        elsif min_or_max == 'max'
          hour = kws.index(kws.max)
          daily_vals['hour'] << hour
          daily_vals['use'] << kws.max
        end
      end
    end
    return nil if daily_vals.empty?

    top = if top == 'all'
            daily_vals['hour'].length
          else
            [top, daily_vals['hour'].length].min # don't try to access indexes that don't exist
          end

    return nil if top.zero?

    daily_vals['use'], daily_vals['hour'] = daily_vals['use'].zip(daily_vals['hour']).sort.reverse.transpose
    daily_vals = daily_vals['hour'][0..top]
    daily_vals.inject { |sum, el| sum + el }.to_f / daily_vals.size
  end

  # TODO: describe what day_of_year_to_date does.
  #
  # @param day_of_year [TODO] TODO
  # @param year [TODO] TODO
  # @return [TODO] TODO
  def day_of_year_to_date(day_of_year, year)
    date = Date.new(year, 1, 1) + day_of_year - 1
    month = date.month
    day = date.day
    [month, day]
  end

  # TODO: describe what calculate_percentile does.
  #
  # @param array [TODO] TODO
  # @param percentile [TODO] TODO
  # @return [TODO] TODO
  def calculate_percentile(array, percentile)
    sorted_array = array.sort
    n = sorted_array.length

    index = (percentile * (n - 1) / 100.0).floor
    fractional_part = (percentile * (n - 1) / 100.0) % 1

    return sorted_array[index] if fractional_part.zero?

    lower_value = sorted_array[index]
    upper_value = sorted_array[index + 1]
    ((1 - fractional_part) * lower_value) + (fractional_part * upper_value)
  end

  # TODO: describe what daily_peak_stats_by_month does.
  #
  # @param timeseries [TODO] TODO
  # @param month_val [TODO] TODO
  # @param stats_option [TODO] TODO
  # @param year [TODO] TODO
  # @return [TODO] TODO
  def daily_peak_stats_by_month(timeseries, month_val, stats_option = 'max', year = 2018)
    daily_peak_by_month = []
    timeseries['total_site_electricity_kw'].each_slice(24).with_index do |kws, doy|
      month, = day_of_year_to_date(doy, year)
      daily_peak_by_month << kws.max if month == month_val
    end
    stats_by_month = nil
    case stats_option
    when 'min'
      stats_by_month = daily_peak_by_month.min
    when 'q1'
      stats_by_month = calculate_percentile(daily_peak_by_month, 25)
    when 'med'
      stats_by_month = calculate_percentile(daily_peak_by_month, 50)
    when 'q3'
      stats_by_month = calculate_percentile(daily_peak_by_month, 75)
    when 'max'
      stats_by_month = daily_peak_by_month.max
    when 'mean'
      stats_by_month = daily_peak_by_month.sum(0.0) / daily_peak_by_month.size
    else
      raise 'unsupported statistics for daily peak outputs'
    end
    stats_by_month
  end

  # TODO: describe what daily_peak_timing_stats_by_month does.
  #
  # @param timeseries [TODO] TODO
  # @param month_val [TODO] TODO
  # @param stats_option [TODO] TODO
  # @param year [TODO] TODO
  # @return [TODO] TODO
  def daily_peak_timing_stats_by_month(timeseries, month_val, stats_option = 'med', year = 2018)
    daily_peak_timing_by_month = []
    timeseries['total_site_electricity_kw'].each_slice(24).with_index do |kws, doy|
      month, = day_of_year_to_date(doy, year)
      daily_peak_timing_by_month << kws.index(kws.max) if month == month_val
    end
    stats_by_month = nil
    if stats_option == 'med'
      stats_by_month = calculate_percentile(daily_peak_timing_by_month, 50)
    elsif stats_option == 'mean'
      stats_by_month = daily_peak_timing_by_month.sum(0.0) / daily_peak_timing_by_month.size
    else
      raise 'unsupported statistics for daily peak timing outputs'
    end
    stats_by_month
  end

  # TODO: describe what grid_peak_schedule does.
  #
  # @param model [OpenStudio::Model::Model] OpenStudio model
  # @param peak_len [TODO] TODO
  # @param timeseries [TODO] TODO
  # @return [TODO] TODO
  def grid_peak_schedule(model, peak_len, timeseries)
    grid_region = model.getBuilding.additionalProperties.getFeatureAsString('grid_region')
    raise 'Unable to find grid region in model building additional properties' unless grid_region.is_initialized

    grid_region = grid_region.get
    load_csv = "#{File.dirname(__FILE__)}/resources/cambium/Load_MidCase_2035/#{grid_region}.csv"
    return nil if !File.file?(load_csv)

    net_load_mwh = CSV.read(load_csv, converters: :float).flatten
    grid_peak_schedule = peak_schedule_generation(net_load_mwh, timeseries['temperature'], peak_len, 1, 'center with peak')

    return grid_peak_schedule
  end

  # TODO: describe what daily_peak_stats_on_grid_peak_by_month does.
  #
  # @param model [OpenStudio::Model::Model] OpenStudio model
  # @param peak_len [TODO] TODO
  # @param timeseries [TODO] TODO
  # @param month_val [TODO] TODO
  # @param stats_option [TODO] TODO
  # @param year [TODO] TODO
  # @return [TODO] TODO
  def daily_peak_stats_on_grid_peak_by_month(model, peak_len, timeseries, month_val, stats_option = 'mean', year = 2018)
    grid_peaks = grid_peak_schedule(model, peak_len, timeseries)
    return nil if grid_peaks.nil?

    daily_peaks = timeseries['total_site_electricity_kw'].zip(grid_peaks).map { |kw, peak| kw * peak }
    daily_peak_by_month = []
    daily_peaks.each_slice(24).with_index do |kws, doy|
      month, = day_of_year_to_date(doy, year)
      daily_peak_by_month << (kws.sum(0.0) / peak_len) if month == month_val
    end
    stats_by_month = nil
    case stats_option
    when 'mean'
      stats_by_month = daily_peak_by_month.sum(0.0) / daily_peak_by_month.size
    else
      raise 'unsupported statistics for daily peak on grid peaks'
    end
    stats_by_month
  end

  # TODO: describe what monthly_energy does.
  #
  # @param timeseries [TODO] TODO
  # @param month_val [TODO] TODO
  # @param stats_option [TODO] TODO
  # @param year [TODO] TODO
  # @return [TODO] TODO
  def monthly_energy(timeseries, month_val, stats_option = 'total', year = 2018)
    daily_energy_by_month = []
    timeseries['total_site_electricity_kw'].each_slice(24).with_index do |kws, doy|
      month, = day_of_year_to_date(doy, year)
      daily_energy_by_month << kws.inject { |sum, el| sum + el }.to_f if month == month_val
    end
    energy_by_month = nil
    if stats_option == 'total'
      energy_by_month = daily_energy_by_month.inject { |sum, el| sum + el }.to_f
    elsif stats_option == 'mean'
      energy_by_month = daily_energy_by_month.inject { |sum, el| sum + el }.to_f / daily_energy_by_month.size
    else
      return nil
    end
    energy_by_month
  end

  # TODO: describe what report_sim_output does.
  #
  # @param runner [OpenStudio::Measure::OSRunner] OpenStudio measure runner
  # @param name [TODO] TODO
  # @param total_val [TODO] TODO
  # @param os_units [TODO] TODO
  # @param desired_units [TODO] TODO
  # @param percent_of_val [TODO] TODO
  # @param significant_digits [Integer, nil] significant digits to round to; nil does not round
  # @return [TODO] TODO
  def report_sim_output(runner, name, total_val, os_units, desired_units, percent_of_val = 1.0,
                        significant_digits: nil)
    if total_val.nil?
      runner.registerInfo("Registering (blank) for #{name}.")
      return
    end
    total_val *= percent_of_val
    val_in_units = if os_units.nil? || desired_units.nil? || (os_units == desired_units)
                     total_val
                   else
                     OpenStudio.convert(total_val, os_units, desired_units).get
                   end
    val_in_units = round_to_significant_digits(val_in_units, significant_digits) if significant_digits
    runner.registerValue(name, val_in_units)
    runner.registerInfo("Registering #{val_in_units.round(2)} for #{name}.")
  end
end

# register the measure to be used by the application
QOIReport.new.registerWithApplication
