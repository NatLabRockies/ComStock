# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
######################################################################
#  Copyright (c) 2008-2013, Alliance for Sustainable Energy.
#  All rights reserved.
#
#  This library is free software you can redistribute it and/or
#  modify it under the terms of the GNU Lesser General Public
#  License as published by the Free Software Foundation either
#  version 2.1 of the License, or (at your option) any later version.
#
#  This library is distributed in the hope that it will be useful,
#  but WITHOUT ANY WARRANTY without even the implied warranty of
#  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
#  Lesser General Public License for more details.
#
#  You should have received a copy of the GNU Lesser General Public
#  License along with this library if not, write to the Free Software
#  Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301  USA
######################################################################

require 'openstudio'
require 'openstudio/ruleset/ShowRunnerOutput'
require_relative '../../../../test/helpers/minitest_helper'
require_relative '../measure'
require 'fileutils'
require 'minitest/autorun'

class MultispeedMinimumFlowTest < Minitest::Test
  # the fields of UnitarySystemPerformance:Multispeed in the EnergyPlus input data dictionary
  NO_LOAD_RATIO = 4
  HEATING_RATIOS = [5, 7].freeze
  COOLING_RATIOS = [6, 8].freeze

  # An EnergyPlus file with nothing but the given objects.
  #
  # @param objects [Hash{String=>Array}] for each object its name, and its fields from the no load ratio on.
  #   nil is a blank field
  def workspace_with(objects)
    workspace = OpenStudio::Workspace.new('Draft'.to_StrictnessLevel, 'EnergyPlus'.to_IddFileType)
    objects.each do |name, ratios|
      idf = OpenStudio::IdfObject.load("UnitarySystemPerformance:Multispeed,#{[name, 2, 2, 'No', *ratios].join(',')};").get
      assert(workspace.addObject(idf).is_initialized)
    end
    workspace
  end

  # @return [OpenStudio::Measure::OSResult] what the measure reports
  def apply(workspace)
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    @returned = MultispeedMinimumFlow.new.run(workspace, runner, OpenStudio::Measure::OSArgumentMap.new)
    runner.result
  end

  # @return [Array<Float, String>] the fields of an object from the no load ratio on, as numbers where they are
  def ratios(workspace, name)
    object = workspace.getObjectsByType('UnitarySystemPerformance:Multispeed'.to_IddObjectType).find { |found| found.nameString == name }
    (NO_LOAD_RATIO...object.numFields).map { |field| object.getString(field, false).get }.map { |text| Float(text, exception: false) || text }
  end

  def messages(list)
    list.map(&:to_s)
  end

  def test_multispeed_minimum_flow
    # load the test model
    translator = OpenStudio::OSVersion::VersionTranslator.new
    path = OpenStudio::Path.new("#{File.dirname(__FILE__)}/in.osm")
    model = translator.loadModel(path)
    assert(!model.empty?)
    model = model.get

    # forward translate OSM file to IDF file
    ft = OpenStudio::EnergyPlus::ForwardTranslator.new
    workspace = ft.translateModel(model)

    objects = workspace.getObjectsByType('UnitarySystemPerformance:Multispeed'.to_IddObjectType)
    assert_equal(18, objects.size)
    before = objects.to_h { |object| [object.nameString, (0...object.numFields).map { |field| object.getString(field, false).get }] }
    assert(before.values.all? { |fields| fields[NO_LOAD_RATIO].empty? }, 'the test needs objects without a no load ratio')
    others = workspace.objects.map(&:to_s).reject { |text| text.start_with?('UnitarySystemPerformance:Multispeed,') }.sort

    result = apply(workspace)
    show_output(result)
    assert_equal('Success', result.value.valueName)

    objects.each do |object|
      fields = (0...object.numFields).map { |field| object.getString(field, false).get }
      # this model's units run their first speed at 40% of the full air flow, heating and cooling
      assert_in_delta(0.4, fields[NO_LOAD_RATIO].to_f, 1.0e-6, object.nameString)
      # and nothing else about them is changed
      fields[NO_LOAD_RATIO] = ''
      assert_equal(before[object.nameString], fields)
    end
    assert_equal(others, workspace.objects.map(&:to_s).reject { |text| text.start_with?('UnitarySystemPerformance:Multispeed,') }.sort)
    assert_match(/18 were modified/, result.stepFinalCondition.get)

    # save the workspace to output directory
    FileUtils.mkdir_p("#{File.dirname(__FILE__)}/output")
    output_file_path = OpenStudio::Path.new("#{File.dirname(__FILE__)}/output/test_output.idf")
    workspace.save(output_file_path, true)
  end

  # the no load ratio is the lower one of the two first speeds, whichever that is
  def test_lower_of_heating_and_cooling_speed_1
    workspace = workspace_with('Heating Lower' => [nil, 0.35, 0.6, 1.0, 0.95], 'Cooling Lower' => [nil, 0.7, 0.45, 0.9, 1.0])
    result = apply(workspace)
    assert_equal('Success', result.value.valueName)
    assert(@returned)
    assert_equal([0.35, 0.35, 0.6, 1.0, 0.95], ratios(workspace, 'Heating Lower'))
    assert_equal([0.45, 0.7, 0.45, 0.9, 1.0], ratios(workspace, 'Cooling Lower'))
    assert_match(/started with 2 /, result.stepInitialCondition.get)
    assert_match(/Of the 2 .* 2 were modified/, result.stepFinalCondition.get)
  end

  # a no load ratio that is there stays, also next to an object that gets one
  def test_no_load_ratio_that_is_there_is_kept
    workspace = workspace_with('Has One' => [0.8, 0.5, 0.4, 1.0, 1.0], 'Has None' => [nil, 0.5, 0.4, 1.0, 1.0])
    result = apply(workspace)
    assert_equal([0.8, 0.5, 0.4, 1.0, 1.0], ratios(workspace, 'Has One'))
    assert_equal([0.4, 0.5, 0.4, 1.0, 1.0], ratios(workspace, 'Has None'))
    assert(messages(result.stepInfo).any? { |text| text.include?('-- Has One --') && text.include?('will not make model changes') })
    assert_match(/Of the 2 .* 1 were modified/, result.stepFinalCondition.get)
  end

  # Without the ratio of both first speeds there is nothing to take the no load ratio from.
  # @todo The message says the object is not changed, but the blank and autosized ratios become 1.0 all the same, which
  #   fixes the first speed at the full air flow. The assertions state what the measure does, not what it should do.
  def test_first_speed_ratio_missing
    workspace = workspace_with('No Heating' => [nil, nil, 0.4, 1.0, 1.0], 'No Cooling' => [nil, 0.5, 'Autosize', 1.0, 1.0])
    result = apply(workspace)
    assert_equal('NA', result.value.valueName)
    assert_equal(['', 1.0, 0.4, 1.0, 1.0], ratios(workspace, 'No Heating'))
    assert_equal(['', 0.5, 1.0, 1.0, 1.0], ratios(workspace, 'No Cooling'))
    assert_match(/Of the 2 .* 0 were modified/, result.stepFinalCondition.get)
  end

  # Blank and autosized ratios of the other speeds become 1.0.
  # @todo Except the last field of the object, which the loop does not reach.
  def test_blank_ratios_of_higher_speeds
    workspace = workspace_with('Blank' => [nil, 0.5, 0.4, nil, 0.9], 'Autosized' => [nil, 0.5, 0.4, 'Autosize', 'Autosize'])
    assert_equal('Success', apply(workspace).value.valueName)
    assert_equal([0.4, 0.5, 0.4, 1.0, 0.9], ratios(workspace, 'Blank'))
    assert_equal([0.4, 0.5, 0.4, 1.0, 'Autosize'], ratios(workspace, 'Autosized'))
  end

  def test_no_multispeed_objects
    result = apply(workspace_with({}))
    assert_equal('NA', result.value.valueName)
    refute(@returned)
    assert(messages(result.stepInfo).any? { |text| text.include?('No UnitarySystemPerformance:Multispeed objects found') })
  end
end
