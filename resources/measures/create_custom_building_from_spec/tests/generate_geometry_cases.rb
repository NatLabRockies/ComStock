# ComStock™, Copyright (c) 2026 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.

# Writes geometry_cases.json: every building form the ComStock sampling distributions can
# produce, as the options_lookup.tsv arguments create_custom_building_from_spec receives.
#
# The forms come from the stock estimation outputs. building_area.tsv and number_stories.json
# are both conditioned on sampling region, building type and size bin, and sampled
# independently given them, so a building type can take any area option together with any
# story option that share a (sampling region, size bin) cell. Aspect ratio comes from
# building_shape.tsv (by building type) and aspect_ratio.tsv (by building shape).
#
# Regenerate when the estimation outputs or options_lookup.tsv change:
#
#   ruby generate_geometry_cases.rb --building-area <dir>/building_area.tsv \
#     --number-stories <dir>/number_stories.json \
#     --building-shape <comstock-estimation>/static_tsvs/doe/building_shape.tsv \
#     --aspect-ratio <comstock-estimation>/static_tsvs/doe/aspect_ratio.tsv --label tsvs-v34

require 'digest'
require 'json'
require 'optparse'

# Builds the geometry case file from the estimation outputs and options_lookup.tsv.
module GenerateGeometryCases
  MEASURE_DIR = 'create_custom_building_from_spec'.freeze

  # building_subtype options belong to a building type by name; the subtype distribution is
  # not among the inputs, so every subtype of a type is treated as reachable
  SUBTYPE_PREFIXES = {
    'large_office' => 'largeoffice_',
    'medium_office' => 'mediumoffice_',
    'warehouse' => 'warehouse_',
    'strip_mall' => 'strip_mall_'
  }.freeze

  # Reads a TSV with Dependency= and Option= columns.
  #
  # @return [Array(Array<String>, Array<String>, Array<Array<String>>)] dependency names,
  #   option names, and the rows
  def self.read_tsv(path)
    lines = File.readlines(path, chomp: true).reject(&:empty?).map { |line| line.split("\t", -1) }
    header = lines.shift
    dependencies = header.take_while { |h| h.start_with?('Dependency=') }.map { |h| h.sub('Dependency=', '') }
    options = header.drop(dependencies.size).map { |h| h.sub('Option=', '') }
    [dependencies, options, lines]
  end

  # The options of each row with a probability above zero, keyed by the row's dependency values.
  #
  # @return [Hash{Array<String> => Array<String>}]
  def self.tsv_support(path)
    dependencies, options, rows = read_tsv(path)
    rows.to_h do |row|
      probabilities = row.drop(dependencies.size).map(&:to_f)
      [row.take(dependencies.size), options.zip(probabilities).select { |_o, p| p.positive? }.map(&:first)]
    end
  end

  # The create_custom_building_from_spec arguments of every option, from options_lookup.tsv.
  #
  # @return [Hash{String => Hash{String => Hash{String => String}}}] parameter => option => arguments
  def self.lookup_arguments(path)
    lookup = Hash.new { |h, k| h[k] = {} }
    File.readlines(path, chomp: true).drop(1).each do |line|
      parameter, option, measure_dir, *arguments = line.split("\t")
      next unless measure_dir == MEASURE_DIR && parameter && !parameter.empty?

      lookup[parameter][option] = arguments.compact.reject(&:empty?).to_h { |a| a.split('=', 2) }
    end
    lookup
  end

  # @return [Hash] the case file contents
  def self.generate(paths, label)
    lookup = lookup_arguments(paths[:options_lookup])
    area_support = tsv_support(paths[:building_area])
    stories = JSON.parse(File.read(paths[:number_stories]))
    shapes = tsv_support(paths[:building_shape])
    aspect_ratios = tsv_support(paths[:aspect_ratio])

    unmapped = []
    forms = Hash.new { |h, k| h[k] = {} }
    stories.each do |region, building_types|
      building_types.each do |building_type, size_bins|
        size_bins.each do |size_bin, distribution|
          area_options = area_support.fetch([region, building_type, size_bin], [])
          distribution.each do |story_option, probability|
            next unless probability.to_f.positive?

            unless lookup['number_stories'].key?(story_option)
              unmapped << { 'parameter' => 'number_stories', 'option' => story_option,
                            'where' => "sampling region #{region}, #{building_type}, size bin #{size_bin}", 'probability' => probability.to_f }
              next
            end
            area_options.each do |area_option|
              unless lookup['building_area'].key?(area_option)
                unmapped << { 'parameter' => 'building_area', 'option' => area_option,
                              'where' => "sampling region #{region}, #{building_type}, size bin #{size_bin}" }
                next
              end
              forms[building_type][[area_option, story_option]] = true
            end
          end
        end
      end
    end

    building_types = forms.keys.sort.to_h do |building_type|
      # building_shape.tsv has no row for some types (grocery), and the 2026-11 sample gave
      # groceries aspect ratios its 'missing' shape row does not allow, so their shape comes
      # from somewhere not among these inputs: test them on every aspect ratio option
      shape_options = shapes.fetch([building_type], [])
      ratios = if shape_options.empty?
                 lookup['aspect_ratio'].keys
               else
                 shape_options.flat_map { |shape| aspect_ratios.fetch([shape], []) }.uniq
               end
      ratios.sort_by!(&:to_f)
      prefix = SUBTYPE_PREFIXES[building_type]
      subtypes = prefix ? lookup['building_subtype'].keys.select { |s| s.start_with?(prefix) } : ['NA']
      [building_type, {
        'building_shapes' => shape_options,
        'subtypes' => subtypes,
        'aspect_ratios' => ratios,
        'forms' => forms[building_type].keys.sort_by { |a, s| [lookup['building_area'][a]['total_bldg_floor_area'].to_f, lookup['number_stories'][s]['num_stories_above_grade'].to_f] }
      }]
    end

    {
      'source' => {
        'label' => label,
        'files' => paths.to_h { |name, path| [name.to_s, { 'name' => File.basename(path), 'sha256' => Digest::SHA256.file(path).hexdigest[0, 16] }] }
      },
      'unmapped_options' => unmapped.uniq,
      'building_types' => building_types,
      'arguments' => ['building_type', 'building_subtype', 'building_area', 'number_stories', 'aspect_ratio'].to_h { |p| [p, lookup.fetch(p)] }
    }
  end
end

if $PROGRAM_NAME == __FILE__
  paths = { options_lookup: File.expand_path('../../../options_lookup.tsv', __dir__) }
  label = nil
  output = File.expand_path('geometry_cases.json', __dir__)
  OptionParser.new do |opts|
    opts.on('--building-area PATH') { |v| paths[:building_area] = v }
    opts.on('--number-stories PATH') { |v| paths[:number_stories] = v }
    opts.on('--building-shape PATH') { |v| paths[:building_shape] = v }
    opts.on('--aspect-ratio PATH') { |v| paths[:aspect_ratio] = v }
    opts.on('--options-lookup PATH') { |v| paths[:options_lookup] = v }
    opts.on('--label LABEL', 'the estimation output version, recorded in the file') { |v| label = v }
    opts.on('--output PATH') { |v| output = v }
  end.parse!
  missing = [:building_area, :number_stories, :building_shape, :aspect_ratio].reject { |k| paths[k] }
  abort "Missing #{missing.map { |k| "--#{k.to_s.tr('_', '-')}" }.join(', ')}" unless missing.empty?
  abort 'Missing --label' unless label

  cases = GenerateGeometryCases.generate(paths, label)
  # one form per line rather than one value per line
  text = JSON.pretty_generate(cases).gsub(/\[\n\s+("[^"]*"),\n\s+("[^"]*")\n\s+\]/) { "[#{Regexp.last_match(1)}, #{Regexp.last_match(2)}]" }
  File.write(output, "#{text}\n")
  forms = cases['building_types'].values.sum { |t| t['forms'].size }
  puts "Wrote #{output}: #{cases['building_types'].size} building types, #{forms} area x story forms"
  cases['unmapped_options'].each { |u| warn "No options_lookup row for #{u['parameter']}=#{u['option']} (#{u['where']})" }
end
