# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.

# Helper methods related to having a meta-measure

# TODO: describe what apply_measures does.
#
# @param measures_dirs [TODO] TODO
# @param measures [TODO] TODO
# @param runner [OpenStudio::Measure::OSRunner] OpenStudio measure runner
# @param model [OpenStudio::Model::Model] OpenStudio model
# @param workflow_json [TODO] TODO
# @param osw_out [TODO] TODO
# @param show_measure_calls [TODO] TODO
# @return [TODO] TODO
def apply_measures(measures_dirs, measures, runner, model, workflow_json = nil, osw_out = nil, show_measure_calls = true)
  require 'openstudio'

  workflow_order = []
  if workflow_json.nil?
    measures.keys.each do |measure_subdir|
      workflow_order << measure_subdir
    end
  else
    # Run measures in the order dictated by the json instead
    JSON.parse(File.read(workflow_json), symbolize_names: true).each do |group|
      group[:group_steps].each do |step|
        step[:measures].each do |measure_subdir|
          next unless measures.keys.include? measure_subdir

          workflow_order << measure_subdir
        end
      end
    end
    # Tack additional measure not found in workflow_json on the end
    measures.keys.each do |measure_subdir|
      next if workflow_order.include? measure_subdir

      workflow_order << measure_subdir
    end
  end

  if !osw_out.nil?
    # Create a workflow based on the measures we're going to call. Convenient for debugging.
    workflowJSON = OpenStudio::WorkflowJSON.new
    workflowJSON.setOswPath(File.expand_path("../#{osw_out}"))
    workflowJSON.addMeasurePath('measures')
    workflowJSON.setSeedFile('seeds/EmptySeedModel.osm')
    steps = OpenStudio::WorkflowStepVector.new
    workflow_order.each do |measure_subdir|
      measures[measure_subdir].each do |args|
        step = OpenStudio::MeasureStep.new(measure_subdir)
        args.each do |k, v|
          next if v.nil?

          step.setArgument(k, v)
        end
        steps.push(step)
      end
    end
    workflowJSON.setWorkflowSteps(steps)
    workflowJSON.save
  end

  # Call each measure in the specified order
  all_measure_results = []
  workflow_order.each do |measure_subdir|
    # Gather measure arguments and call measure

    # Find the full measure path in one of the measures directories
    full_measure_path = nil
    measures_dirs.each do |measures_dir|
      potential_measure_path = File.join(measures_dir, measure_subdir, 'measure.rb')
      if File.exist?(potential_measure_path)
        full_measure_path = potential_measure_path
        break
      end
    end
    if full_measure_path.nil?
      register_error("Could not find #{measure_subdir} in any of #{measures_dirs}", runner)
    end

    measure_instance = get_measure_instance(full_measure_path)
    measures[measure_subdir].each do |args|
      argument_map = get_argument_map(model, measure_instance, args, nil, measure_subdir, runner)
      if show_measure_calls
        print_measure_call(args, measure_subdir, runner)
      end

      measure_result = run_measure(model, measure_instance, argument_map, runner) # true, false, 'NA'
      if !measure_result
        return false
      end

      all_measure_results << measure_result # true, 'NA'
    end
  end

  # Determine how many measures were applicable or not applicable
  num_not_applicable = all_measure_results.count('NA')
  num_applicable = all_measure_results.count - num_not_applicable
  runner.registerInfo("#{num_applicable} measures were applicable, #{num_not_applicable} were not applicable")

  # Return true if one or more are applicable
  # Only return NA if ALL measures are NA
  return true if num_applicable > 0

  return 'NA'
end

# TODO: describe what print_measure_call does.
#
# @param measure_args [TODO] TODO
# @param measure_dir [TODO] TODO
# @param runner [OpenStudio::Measure::OSRunner] OpenStudio measure runner
# @return [TODO] TODO
def print_measure_call(measure_args, measure_dir, runner)
  if measure_args.nil? || measure_dir.nil?
    return
  end

  args_s = hash_to_string(measure_args, delim = ' -> ', separator = " \n")
  if args_s.empty?
    runner.registerInfo("Calling #{measure_dir} measure with no arguments.")
  else
    runner.registerInfo("Calling #{measure_dir} measure with arguments:\n#{args_s}")
  end
end

# TODO: describe what get_measure_instance does.
#
# @param measure_rb_path [TODO] TODO
# @return [TODO] TODO
def get_measure_instance(measure_rb_path)
  # Parse XML file for class name
  require 'rexml/document'
  require 'rexml/xpath'
  xmldoc = REXML::Document.new(File.read(measure_rb_path.sub('.rb', '.xml')))
  measure_class = REXML::XPath.first(xmldoc, '//measure/class_name').text
  # Create new instance
  require(measure_rb_path)
  measure = eval(measure_class).new
  return measure
end

# TODO: describe what validate_measure_args does.
#
# @param measure_args [TODO] TODO
# @param provided_args [TODO] TODO
# @param lookup_file [TODO] TODO
# @param measure_name [TODO] TODO
# @param runner [OpenStudio::Measure::OSRunner] OpenStudio measure runner
# @return [TODO] TODO
def validate_measure_args(measure_args, provided_args, lookup_file, measure_name, runner = nil)
  measure_arg_names = measure_args.map(&:name)
  lookup_file_str = ''
  if !lookup_file.nil?
    lookup_file_str = " in #{lookup_file}"
  end
  # Verify all arguments have been provided
  measure_args.each do |arg|
    next if provided_args.keys.include?(arg.name)
    next if !arg.required

    register_error("Required argument '#{arg.name}' not provided#{lookup_file_str} for measure '#{measure_name}'.", runner)
  end
  provided_args.keys.each do |k|
    next if measure_arg_names.include?(k)

    register_error("Extra argument '#{k}' specified#{lookup_file_str} for measure '#{measure_name}'.", runner)
  end
  # Check for valid argument values
  measure_args.each do |arg|
    # Get measure provided arg
    if provided_args[arg.name].nil?
      next unless arg.required

      register_error("Required argument '#{arg.name}' for measure '#{measure_name}' must have a value provided.", runner)

    else
      provided_args[arg.name] = provided_args[arg.name].to_s
    end
    case arg.type.valueName.downcase
    when 'boolean'
      if !['true', 'false'].include?(provided_args[arg.name])
        register_error("Value of '#{provided_args[arg.name]}' for argument '#{arg.name}' and measure '#{measure_name}' must be 'true' or 'false'.", runner)
      end
    when 'double'
      if !provided_args[arg.name].is_number?
        register_error("Value of '#{provided_args[arg.name]}' for argument '#{arg.name}' and measure '#{measure_name}' must be a number.", runner)
      end
    when 'integer'
      if !provided_args[arg.name].is_integer?
        register_error("Value of '#{provided_args[arg.name]}' for argument '#{arg.name}' and measure '#{measure_name}' must be an integer.", runner)
      end
    when 'string'
      # no op
    when 'choice'
      if !arg.choiceValues.include?(provided_args[arg.name])
        register_error("Value of '#{provided_args[arg.name]}' for argument '#{arg.name}' and measure '#{measure_name}' must be one of: #{arg.choiceValues}.", runner)
      end
    end
  end
  return provided_args
end

# TODO: describe what get_argument_map does.
#
# @param model [OpenStudio::Model::Model] OpenStudio model
# @param measure [TODO] TODO
# @param provided_args [TODO] TODO
# @param lookup_file [TODO] TODO
# @param measure_name [TODO] TODO
# @param runner [OpenStudio::Measure::OSRunner] OpenStudio measure runner
# @return [TODO] TODO
def get_argument_map(model, measure, provided_args, lookup_file, measure_name, runner = nil)
  require 'openstudio'
  measure_args = measure.arguments(model)
  provided_args = validate_measure_args(measure_args, provided_args, lookup_file, measure_name, runner)

  # Convert to argument map needed by OS
  argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(measure_args)
  measure_args.each do |arg|
    temp_arg_var = arg.clone
    if provided_args[arg.name]
      temp_arg_var.setValue(provided_args[arg.name])
    end
    argument_map[arg.name] = temp_arg_var
  end
  return argument_map
end

# TODO: describe what run_measure does.
#
# @param model [OpenStudio::Model::Model] OpenStudio model
# @param measure [TODO] TODO
# @param argument_map [TODO] TODO
# @param runner [OpenStudio::Measure::OSRunner] OpenStudio measure runner
# @return [TODO] TODO
def run_measure(model, measure, argument_map, runner)
  require 'openstudio'
  begin
    # run the measure
    runner_child = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    if model.instance_of? OpenStudio::Workspace
      runner_child.setLastOpenStudioModel(runner.lastOpenStudioModel.get)
    end
    start_time = Time.new
    measure.run(model, runner_child, argument_map)
    result_child = runner_child.result
    end_time = Time.new

    # get initial and final condition
    if result_child.initialCondition.is_initialized
      runner.registerInitialCondition(result_child.initialCondition.get.logMessage)
    end
    if result_child.finalCondition.is_initialized
      runner.registerFinalCondition(result_child.finalCondition.get.logMessage)
    end

    # log messages
    result_child.warnings.each do |warning|
      runner.registerWarning(warning.logMessage)
    end
    result_child.info.each do |info|
      runner.registerInfo(info.logMessage)
    end
    result_child.errors.each do |error|
      runner.registerError(error.logMessage)
    end
    if !result_child.errors.empty?
      return false
    end

    # log all the measure arguments
    measure_name = measure.name.to_s.downcase.gsub(' ', '_')
    argument_map.each do |arg_name, arg|
      runner.registerValue("#{measure_name}_#{arg.name}", arg.valueAsString.to_s)
    end

    # log runtime for detecting measure hotspots within meta-measure
    runner.registerInfo("#{measure_name} runtime: #{(end_time - start_time).round(1)} seconds")

    # convert a return false in the measure to a return false and error here.
    if result_child.value.valueName == 'Fail'
      runner.registerError('The measure was not successful')
      return false
    elsif result_child.value.valueName == 'NA'
      runner.registerValue("#{measure_name}_applicable", false) # For understanding multi-measure upgrades in results_csv
      return 'NA'
    else
      runner.registerValue("#{measure_name}_applicable", true) # For understanding multi-measure upgrades in results_csv
      runner.registerInfo("The measure was successful - value.valueName return was `#{result_child.value.valueName}`")
    end
  rescue ScriptError, StandardError, NoMemoryError => e
    runner.registerError("Measure Failed with Error: #{e.class}: #{e.message}\n#{e.backtrace.join("\n")}")
    return false
  end
  return true
end

# TODO: describe what hash_to_string does.
#
# @param hash [TODO] TODO
# @param delim [TODO] TODO
# @param separator [TODO] TODO
# @return [TODO] TODO
def hash_to_string(hash, delim = '=', separator = ',')
  hash_s = ''
  hash.each do |k, v|
    hash_s << "#{k}#{delim}#{v}#{separator}"
  end
  if !hash_s.empty?
    hash_s = hash_s.chomp(separator.to_s)
  end
  return hash_s
end

# TODO: describe what register_error does.
#
# @param msg [TODO] TODO
# @param runner [OpenStudio::Measure::OSRunner] OpenStudio measure runner
# @return [TODO] TODO
def register_error(msg, runner = nil)
  raise "ERROR: #{msg}" if runner.nil?

  runner.registerError(msg)
  raise msg # OS 2.0 will handle this more gracefully
end

# TODO: describe what check_file_exists does.
#
# @param full_path [TODO] TODO
# @param runner [OpenStudio::Measure::OSRunner] OpenStudio measure runner
# @return [TODO] TODO
def check_file_exists(full_path, runner = nil)
  return if File.exist?(full_path)

  register_error("Cannot find file #{full_path}.", runner)
end

# TODO: describe what check_dir_exists does.
#
# @param full_path [TODO] TODO
# @param runner [OpenStudio::Measure::OSRunner] OpenStudio measure runner
# @return [TODO] TODO
def check_dir_exists(full_path, runner = nil)
  return if Dir.exist?(full_path)

  register_error("Cannot find directory #{full_path}.", runner)
end

# TODO: describe what update_args_hash does.
#
# @param hash [TODO] TODO
# @param key [TODO] TODO
# @param args [TODO] TODO
# @param add_new [TODO] TODO
# @return [TODO] TODO
def update_args_hash(hash, key, args, add_new = true)
  if !hash.keys.include? key
    hash[key] = [args]
  elsif add_new
    hash[key] << args
  else # merge new arguments into existing
    args.each do |k, v|
      hash[key][0][k] = v
    end
  end
end

# @todo Describe the String class.
class String
  # TODO: describe what is_number? does.
  #
  # @return [TODO] TODO
  def is_number?
    true if Float(self)
  rescue StandardError
    false
  end

  # TODO: describe what is_integer? does.
  #
  # @return [Boolean] TODO
  def is_integer?
    if !is_number?
      return false
    end
    if Integer(Float(self)).to_f != Float(self)
      return false
    end

    return true
  end
end
