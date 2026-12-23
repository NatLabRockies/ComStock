# ComStock™, Copyright (c) 2026 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.

# The building forms in geometry_cases.json (written by generate_geometry_cases.rb), turned into
# the arguments a ComStock datapoint passes create_custom_building_from_spec: the
# options_lookup.tsv rows for building type, subtype, floor area, stories and aspect ratio.

require 'json'

# Reads geometry_cases.json and builds test cases from it.
module GeometryCases
  CASE_FILE = File.expand_path('geometry_cases.json', __dir__)

  # Forms that fail in the geometry stage for a known reason, keyed by Case#key, with the
  # reason. The extremes test builds each of them: it skips while one fails and fails once it
  # builds, so the entry is taken out. The sweep reports them apart from new failures.
  INTERSECTION_LOSES_AREA = 'intersecting surfaces loses 0.07-0.13 m2 from a few surfaces ("Initial area of surface ... ' \
                            'does not equal post intersection area"), with or without the comstock-typical story wall ' \
                            'alignment; not yet diagnosed (2026-12)'.freeze
  ZERO_AREA_SURFACE = 'OpenStudio raises "Cannot create a surface with vertices" for a zero-area surface while ' \
                      'building an 8-story grocery; not yet diagnosed (2026-12)'.freeze
  KNOWN_FAILURES = {
    ['grocery', 'NA', '12001_30000', '8', '1'] => ZERO_AREA_SURFACE,
    ['grocery', 'NA', '30001_40000', '8', '1'] => ZERO_AREA_SURFACE,
    ['large_hotel', 'NA', '3001_8000', '3', '1'] => INTERSECTION_LOSES_AREA,
    ['primary_school', 'NA', '80001_100000', '3', '4'] => INTERSECTION_LOSES_AREA,
    ['secondary_school', 'NA', '64001_70000', '4', '1'] => INTERSECTION_LOSES_AREA,
    ['secondary_school', 'NA', '80001_100000', '2', '5'] => INTERSECTION_LOSES_AREA
  }.freeze

  # The known failures as cases, so they are built even when no extreme lands on them.
  #
  # @return [Array<Case>]
  def self.known_failures(path = CASE_FILE)
    KNOWN_FAILURES.keys.map { |key| build('known failure', *key, path) }
  end

  # One building form: its options and the arguments they set.
  Case = Struct.new(:kind, :building_type, :subtype, :area, :stories, :aspect_ratio, :arguments) do
    # @return [String] the options, readable and unique among cases
    def name
      "#{building_type} #{subtype} area #{area} stories #{stories} aspect #{aspect_ratio}"
    end

    # @return [String] the name as a method or directory name
    def slug
      name.downcase.gsub(/[^a-z0-9]+/, '_').gsub(/\A_|_\z/, '')
    end

    # @return [Array<String>] the options that identify the form, for matching known failures
    def key
      [building_type, subtype, area, stories, aspect_ratio]
    end

    # @return [Float] total floor area, ft2
    def floor_area_ft2
      arguments.fetch('total_bldg_floor_area').to_f
    end

    # @return [Float] floor area per story, ft2
    def floor_plate_ft2
      floor_area_ft2 / arguments.fetch('num_stories_above_grade').to_f
    end
  end

  # @return [Hash] the parsed case file
  def self.data(path = CASE_FILE)
    @data ||= {}
    @data[path] ||= JSON.parse(File.read(path))
  end

  # The options_lookup arguments of one form, merged in the order the options are applied.
  #
  # @return [Hash{String => String}]
  def self.arguments(building_type, subtype, area, stories, aspect_ratio, path = CASE_FILE)
    lookup = data(path).fetch('arguments')
    {}.merge(lookup.fetch('building_type').fetch(building_type))
      .merge(lookup.fetch('building_subtype').fetch(subtype))
      .merge(lookup.fetch('building_area').fetch(area))
      .merge(lookup.fetch('number_stories').fetch(stories))
      .merge(lookup.fetch('aspect_ratio').fetch(aspect_ratio))
  end

  # @return [Case]
  def self.build(kind, building_type, subtype, area, stories, aspect_ratio, path = CASE_FILE)
    Case.new(kind, building_type, subtype, area, stories, aspect_ratio,
             arguments(building_type, subtype, area, stories, aspect_ratio, path))
  end

  # Every form, with every subtype of its building type.
  #
  # @param aspect [Symbol] :ends for the smallest and largest aspect ratio of each type,
  #   :all for every one
  # @return [Array<Case>]
  def self.all(aspect: :ends, path: CASE_FILE)
    data(path).fetch('building_types').flat_map do |building_type, type_data|
      ratios = type_data.fetch('aspect_ratios')
      ratios = [ratios.first, ratios.last].uniq if aspect == :ends
      type_data.fetch('subtypes').flat_map do |subtype|
        type_data.fetch('forms').flat_map do |area, stories|
          ratios.map { |ratio| build('form', building_type, subtype, area, stories, ratio, path) }
        end
      end
    end
  end

  # The edges of each building type's forms, for every subtype: the smallest floor plate at the
  # squarest and the most elongated aspect ratio, the largest floor plate at the most elongated,
  # the most stories and the largest floor area at the squarest. Repeats are dropped.
  #
  # @return [Array<Case>]
  def self.extremes(path = CASE_FILE)
    cases = data(path).fetch('building_types').flat_map do |building_type, type_data|
      squarest = type_data.fetch('aspect_ratios').first
      longest = type_data.fetch('aspect_ratios').last
      type_data.fetch('subtypes').flat_map do |subtype|
        forms = type_data.fetch('forms').map { |area, stories| build('form', building_type, subtype, area, stories, squarest, path) }
        stories_of = ->(c) { c.arguments.fetch('num_stories_above_grade').to_f }
        smallest_plate = forms.min_by { |c| [c.floor_plate_ft2, -stories_of.call(c)] }
        largest_plate = forms.max_by(&:floor_plate_ft2)
        tallest = forms.max_by { |c| [stories_of.call(c), c.floor_area_ft2] }
        largest = forms.max_by { |c| [c.floor_area_ft2, -stories_of.call(c)] }
        [
          ['smallest floor', smallest_plate, squarest],
          ['narrowest', smallest_plate, longest],
          ['longest', largest_plate, longest],
          ['tallest', tallest, squarest],
          ['largest', largest, squarest]
        ].map { |kind, form, ratio| build(kind, building_type, subtype, form.area, form.stories, ratio, path) }
      end
    end
    cases.uniq(&:key)
  end
end
