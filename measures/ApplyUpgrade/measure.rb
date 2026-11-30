# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.

require 'csv'
require 'openstudio'
File.absolute_path(File.join(__dir__, '..', '..', 'lib', 'resources'))

# start the measure
class ApplyUpgrade < OpenStudio::Ruleset::ModelUserScript
  # human readable name
  def name
    'Apply Upgrade'
  end

  # human readable description
  def description
    'Measure that applies an upgrade (one or more child measures) to a building model based on the specified logic.'
  end

  # human readable description of modeling approach
  def modeler_description
    'Determines if the upgrade should apply to a given building model. If so, calls one or more child measures with the appropriate arguments.'
  end

  # TODO: describe what num_options does.
  #
  # @return [TODO] TODO
  def num_options
    200 # Synced with SimulationOutputReport measure
  end

  # TODO: describe what num_costs_per_option does.
  #
  # @return [TODO] TODO
  def num_costs_per_option
    2 # Synced with SimulationOutputReport measure
  end

  # define the arguments that the user will input
  def arguments(_model)
    args = OpenStudio::Ruleset::OSArgumentVector.new

    # Make string arg for upgrade name
    upgrade_name = OpenStudio::Ruleset::OSArgument.makeStringArgument('upgrade_name', true)
    upgrade_name.setDisplayName('Upgrade Name')
    upgrade_name.setDescription('User-specificed name that describes the upgrade.')
    upgrade_name.setDefaultValue('My Upgrade')
    args << upgrade_name

    for option_num in 1..num_options

      # Option name argument
      option = OpenStudio::Ruleset::OSArgument.makeStringArgument("option_#{option_num}", (option_num == 1))
      option.setDisplayName("Option #{option_num}")
      option.setDescription('Specify the parameter|option as found in resources\\options_lookup.tsv.')
      args << option

      # Option Apply Logic argument
      option_apply_logic = OpenStudio::Ruleset::OSArgument.makeStringArgument("option_#{option_num}_apply_logic", false)
      option_apply_logic.setDisplayName("Option #{option_num} Apply Logic")
      option_apply_logic.setDescription("Logic that specifies if the Option #{option_num} upgrade will apply based on the existing building's options. Specify one or more parameter|option as found in resources\\options_lookup.tsv. When multiple are included, they must be separated by '||' for OR and '&&' for AND, and using parentheses as appropriate. Prefix an option with '!' for not.")
      args << option_apply_logic

      for cost_num in 1..num_costs_per_option

        # Option Cost Value argument
        cost_value = OpenStudio::Ruleset::OSArgument.makeDoubleArgument("option_#{option_num}_cost_#{cost_num}_value",
                                                                        false)
        cost_value.setDisplayName("Option #{option_num} Cost #{cost_num} Value")
        cost_value.setDescription("Total option #{option_num} cost is the sum of all: (Cost N Value) x (Cost N Multiplier).")
        cost_value.setUnits('$')
        args << cost_value

        # Option Cost Multiplier argument
        choices = [
          '',
          'Fixed (1)',
          'Wall Area, Above-Grade, Conditioned (ft^2)',
          'Wall Area, Above-Grade, Exterior (ft^2)',
          'Wall Area, Below-Grade (ft^2)',
          'Floor Area, Conditioned (ft^2)',
          'Floor Area, Attic (ft^2)',
          'Floor Area, Lighting (ft^2)',
          'Roof Area (ft^2)',
          'Window Area (ft^2)',
          'Door Area (ft^2)',
          'Duct Surface Area (ft^2)',
          'Size, Heating System (kBtu/h)',
          'Size, Cooling System (kBtu/h)',
          'Size, Water Heater (gal)'
        ]
        cost_multiplier = OpenStudio::Ruleset::OSArgument.makeChoiceArgument(
          "option_#{option_num}_cost_#{cost_num}_multiplier", choices, false
        )
        cost_multiplier.setDisplayName("Option #{option_num} Cost #{cost_num} Multiplier")
        cost_multiplier.setDescription("Total option #{option_num} cost is the sum of all: (Cost N Value) x (Cost N Multiplier).")
        cost_multiplier.setDefaultValue(choices[0])
        args << cost_multiplier
      end

      # Option Lifetime argument
      option_lifetime = OpenStudio::Ruleset::OSArgument.makeDoubleArgument("option_#{option_num}_lifetime", false)
      option_lifetime.setDisplayName("Option #{option_num} Lifetime")
      option_lifetime.setDescription('The option lifetime.')
      option_lifetime.setUnits('years')
      args << option_lifetime
    end

    # Package Apply Logic argument
    package_apply_logic = OpenStudio::Ruleset::OSArgument.makeStringArgument('package_apply_logic', false)
    package_apply_logic.setDisplayName('Package Apply Logic')
    package_apply_logic.setDescription("Logic that specifies if the entire package upgrade (all options) will apply based on the existing building's options. Specify one or more parameter|option as found in resources\\options_lookup.tsv. When multiple are included, they must be separated by '||' for OR and '&&' for AND, and using parentheses as appropriate. Prefix an option with '!' for not.")
    args << package_apply_logic

    # Make integer arg to run measure [1 is run, 0 is no run]
    run_measure = OpenStudio::Ruleset::OSArgument.makeIntegerArgument('run_measure', true)
    run_measure.setDisplayName('Run Measure')
    run_measure.setDescription('integer argument to run measure [1 is run, 0 is no run]')
    run_measure.setDefaultValue(1)
    args << run_measure

    args
  end

  # define what happens when the measure is run
  def run(model, runner, user_arguments)
    super(model, runner, user_arguments)

    # use the built-in error checking
    return false unless runner.validateUserArguments(arguments(model), user_arguments)

    # Return N/A if not selected to run
    run_measure = runner.getIntegerArgumentValue('run_measure', user_arguments)
    if run_measure == 0
      runner.registerAsNotApplicable("Run Measure set to #{run_measure}.")
      return true
    end

    upgrade_name = runner.getStringArgumentValue('upgrade_name', user_arguments)

    # Retrieve Option X argument values
    options = {}
    for option_num in 1..num_options
      if option_num == 1
        arg = runner.getStringArgumentValue("option_#{option_num}", user_arguments)
      else
        arg = runner.getOptionalStringArgumentValue("option_#{option_num}", user_arguments)
        next  unless arg.is_initialized

        arg = arg.get
      end
      next if arg.strip.empty?

      unless arg.include?('|')
        runner.registerError("Option #{option_num} is missing the '|' delimiter.")
        return false
      end

      options[option_num] = arg.strip
    end

    # Retrieve Option X Apply Logic argument values
    options_apply_logic = {}
    for option_num in 1..num_options
      arg = runner.getOptionalStringArgumentValue("option_#{option_num}_apply_logic", user_arguments)
      next unless arg.is_initialized

      arg = arg.get
      next if arg.strip.empty?

      unless arg.include?('|')
        runner.registerError("Option #{option_num} Apply Logic is missing the '|' delimiter.")
        return false
      end

      unless options.keys.include?(option_num)
        runner.registerError("Option #{option_num} Apply Logic was provided, but a corresponding Option #{option_num} was not provided.")
        return false
      end

      options_apply_logic[option_num] = arg.strip
    end

    # Retrieve Package Apply Logic argument value
    arg = runner.getOptionalStringArgumentValue('package_apply_logic', user_arguments)
    if arg.is_initialized
      arg = arg.get
      if arg.strip.empty?
        package_apply_logic = nil
      else
        unless arg.include?('|')
          runner.registerError("Package Apply Logic is missing the '|' delimiter.")
          return false
        end
        package_apply_logic = arg.strip
      end
    else
      package_apply_logic = nil
    end

    # Get file/dir paths
    resources_dir = File.absolute_path(File.join(File.dirname(__FILE__), '..', '..', 'lib', 'resources')) # Should have been uploaded per 'Additional Analysis Files' in PAT
    check_dir_exists(resources_dir, runner)
    characteristics_dir = File.absolute_path(File.join(File.dirname(__FILE__), '..', '..', 'lib', 'housing_characteristics')) # Should have been uploaded per 'Additional Analysis Files' in PAT
    check_dir_exists(characteristics_dir, runner)
    buildstock_file = File.join(resources_dir, 'buildstock.rb')
    measures_dirs = [File.join(resources_dir, 'measures')]
    lookup_file = File.join(resources_dir, 'options_lookup.tsv')

    # Load buildstock_file
    require File.join(File.dirname(buildstock_file), File.basename(buildstock_file, File.extname(buildstock_file)))

    # Add openstudio GEB gem measures dir, if installed
    geb_gem_dir = openstudio_geb_gem_measures_dir(runner)
    measures_dirs << geb_gem_dir unless geb_gem_dir.nil?
    measures_dirs.each do |md|
      check_dir_exists(md, runner)
    end

    # Retrieve workflow_json from BuildExistingModel measure if provided
    workflow_json = get_value_from_runner_past_results(runner, 'workflow_json', 'build_existing_model', false)
    workflow_json = File.join(resources_dir, workflow_json) unless workflow_json.nil?

    # Process package apply logic if provided
    apply_package_upgrade = true
    unless package_apply_logic.nil?
      # Apply this package?
      apply_package_upgrade = evaluate_logic(package_apply_logic, runner)
      return false if apply_package_upgrade.nil?
    end

    measures = {}
    if apply_package_upgrade
      # Obtain measures and arguments to be called
      # Process options apply logic if provided
      options.each do |option_num, option|
        parameter_name, option_name = option.split('|')

        # Apply this option?
        apply_option_upgrade = true
        if options_apply_logic.include?(option_num)
          apply_option_upgrade = evaluate_logic(options_apply_logic[option_num], runner)
          return false if apply_option_upgrade.nil?
        end

        unless apply_option_upgrade
          runner.registerInfo("Parameter #{parameter_name}, Option #{option_name} will not be applied.")
          next
        end

        # Print this option assignment
        print_option_assignment(parameter_name, option_name, runner)

        # Register cost values/multipliers/lifetime for applied options; used by the SimulationOutputReport measure
        for cost_num in 1..num_costs_per_option
          cost_value = runner.getOptionalDoubleArgumentValue("option_#{option_num}_cost_#{cost_num}_value",
                                                             user_arguments)
          cost_value = 0.0 if cost_value.nil?
          cost_mult = runner.getStringArgumentValue("option_#{option_num}_cost_#{cost_num}_multiplier", user_arguments)
          register_value(runner, "option_%02d_cost_#{cost_num}_value_to_apply" % option_num, cost_value.to_s)
          register_value(runner, "option_%02d_cost_#{cost_num}_multiplier_to_apply" % option_num, cost_mult)
        end
        lifetime = runner.getOptionalDoubleArgumentValue("option_#{option_num}_lifetime", user_arguments)
        lifetime = 0.0 if lifetime.nil?
        register_value(runner, 'option_%02d_lifetime_to_apply' % option_num, lifetime.to_s)

        # Check file/dir paths exist
        check_file_exists(lookup_file, runner)

        # Get measure name and arguments associated with the option
        options_measure_args = get_measure_args_from_option_names(lookup_file, [option_name], parameter_name, runner)
        options_measure_args[option_name].each do |measure_subdir, args_hash|
          update_args_hash(measures, measure_subdir, args_hash, false)
        end
      end

      # Add measure arguments from existing building; mainly used to apply fault measures after upgrade measures
      parameters = get_parameters_ordered_from_options_lookup_tsv(resources_dir, nil)
      measures.keys.each do |measure_subdir|
        parameters.each do |parameter_name|
          existing_option_name = get_value_from_runner_past_results(runner, parameter_name, 'build_existing_model',
                                                                    false)
          next if existing_option_name.nil? # Don't look for measure args for measures missing in build_existing_model

          options_measure_args = get_measure_args_from_option_names(lookup_file, [existing_option_name],
                                                                    parameter_name, runner)
          options_measure_args[existing_option_name].each do |measure_subdir2, args_hash|
            next if measure_subdir != measure_subdir2

            # Append any new arguments
            new_args_hash = {}
            args_hash.each do |k, v|
              next if measures[measure_subdir][0].key?(k)

              new_args_hash[k] = v
            end
            update_args_hash(measures, measure_subdir, new_args_hash, false)
          end
        end
      end

      measures_result = apply_measures(measures_dirs, measures, runner, model, workflow_json, 'measures-upgrade.osw',
                                       true)
      if !measures_result
        runner.registerWarning("Result of apply_measures was coerced as false - `#{measures_result}`")
        return false
      elsif measures_result == 'NA'
        runner.registerAsNotApplicable('Upgrade was not applicable')
        runner.haltWorkflow('Invalid')
        return false
      else
        runner.registerInfo("Result of apply_measures was `#{measures_result}`")
      end
    end

    # Register the upgrade name
    register_value(runner, 'upgrade_name', upgrade_name)

    if measures.empty?
      # Upgrade not applied; don't re-run existing home simulation
      runner.haltWorkflow('Invalid')
      return false
    end

    true
  end
end

# register the measure to be used by the application
ApplyUpgrade.new.registerWithApplication
