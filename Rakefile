require 'rake/testtask'
require 'parallel'
require 'rubocop/rake_task'
require 'rexml/document'
require 'json'
require 'csv'

def run_measure_tests(file_list, summary: nil)
  reports_root = ENV.fetch('MINITEST_REPORTERS_REPORTS_DIR', File.expand_path('test/reports'))
  runner = File.join(__dir__, 'test/helpers/measure_test_runner.rb')
  load_paths = $LOAD_PATH.join(File::PATH_SEPARATOR)

  # Wait for all subprocesses to finish before propagating a failure.
  results = Parallel.map(file_list, in_threads: Parallel.processor_count) do |file|
    process_failure = nil
    test_failures = []
    failed_count = 0
    skipped_count = 0
    passes = []
    discovered_count = nil
    reported_count = 0
    report_dir = File.expand_path(File.join(reports_root, file.sub(/\.rb\z/, '')))
    discovery_file = File.join(report_dir, 'discovered.json')
    FileUtils.mkdir_p(report_dir) if summary
    FileUtils.rm_f(Dir.glob(File.join(report_dir, 'TEST-*.xml')))
    FileUtils.rm_f(discovery_file) if summary

    puts "Running test #{file}"
    args = ['-I', load_paths, runner, File.expand_path(file), report_dir]
    args << discovery_file if summary
    ruby(*args, verbose: false) do |success, status|
      process_failure = status.exited? ? "exit #{status.exitstatus}" : status.to_s unless success
    end

    discovered_count = JSON.parse(File.read(discovery_file)) if summary && File.exist?(discovery_file)
    reports = Dir.glob(File.join(report_dir, 'TEST-*.xml'))
    test_cases = reports.flat_map { |report| REXML::Document.new(File.read(report)).get_elements('//testcase') }
    reported_count = test_cases.size
    if discovered_count && (!discovered_count.is_a?(Integer) || discovered_count.negative? || reported_count > discovered_count)
      discovered_count = nil
      reported_count = 0
      raise "JUnit results exceed or invalidate the discovered test count for #{file}"
    end
    test_cases.each do |test_case|
      name = "#{test_case.attributes['classname']}##{test_case.attributes['name']}"
      failures = test_case.get_elements('failure|error')
      if failures.empty?
        if test_case.get_elements('skipped').empty?
          passes << name if summary
        else
          skipped_count += 1
        end
      else
        failed_count += 1
        failures.each do |failure|
          attribute = failure.attributes.get_attribute('message')
          raw_message = attribute&.to_s
          message = raw_message&.slice(0, 1000)&.sub(/&[^;]*\z/, '')
          message = REXML::Text.unnormalize(message, failure.document.doctype) if message
          message = "#{message}... [truncated]" if raw_message && raw_message.length > 1000
          test_failures << "  #{name}: #{message}"
        end
      end
    end

    raise process_failure if process_failure
    if test_cases.empty?
      raise "No JUnit test cases were produced by #{file}"
    end
    raise "No valid test discovery count was produced by #{file}" if summary && discovered_count.nil?
    if summary && reported_count != discovered_count
      raise "JUnit reported #{reported_count} of #{discovered_count} discovered tests"
    end
    raise 'JUnit reports contain failures or errors' unless test_failures.empty?

    { file: file, passes: passes, failed_count: failed_count, skipped_count: skipped_count, discovered_count: discovered_count, reported_count: reported_count }
  rescue StandardError => e
    reason = [process_failure, e.message].compact.uniq.join('; ')
    message = "FAIL: #{file} (#{reason})"
    message += "\n#{test_failures.join("\n")}" unless test_failures.empty?
    { file: file, passes: passes, failed_count: failed_count, skipped_count: skipped_count, discovered_count: discovered_count, reported_count: reported_count, error: message }
  end

  if summary
    results.each do |result|
      summary[:passes][result[:file]] = result[:passes] unless result[:passes].empty?
      summary[:failed_count] += result[:failed_count]
      summary[:skipped_count] += result[:skipped_count]
      summary[:discovered_counts] << result[:discovered_count]
      summary[:reported_count] += result[:reported_count]
    end
  end
  errors = results.filter_map { |result| result[:error] }
  if summary
    summary[:errors] = errors
    summary[:completed] = true
  end

  raise "Measure test failures (#{errors.length}):\n#{errors.join("\n")}" unless errors.empty?
end

# Formats "<group>_measure_tests:\n<details>" failure entries for the step summary: the group name
# in bold, followed by its details as an indented (code block) section.
def bold_group_names(group_failures)
  group_failures.map do |failure|
    group_name, group_details = failure.split("\n", 2)
    "**#{group_name}**\n\n#{group_details.to_s.gsub(/^/, '    ')}"
  end.join("\n\n")
end

# Runs the test runner's own tests in test/helpers and aborts if any of them failed. Unlike the
# measure tests, they write nothing to the GitHub step summary; a failure is reported in the log.
# The summary is still collected so every discovered helper test is checked to have reported.
def run_helper_tests(files)
  puts 'Running all helper tests:'
  summary = { passes: {}, failed_count: 0, skipped_count: 0, discovered_counts: [], reported_count: 0, completed: false }
  begin
    run_measure_tests(files, summary: summary)
  rescue StandardError => e
    summary[:errors] = [e.message] unless summary[:completed]
  end

  errors = summary.fetch(:errors, [])
  abort "Helper test failures (#{errors.length}):\n#{errors.join("\n\n")}" unless errors.empty?
end

# Builds every building form in geometry_cases.json through create_custom_building_from_spec's
# geometry stage, one process per shard, then merges the shards' CSVs and aborts if a form
# failed that GeometryCases::KNOWN_FAILURES does not list. Reports go to GEOMETRY_SWEEP_DIR.
def run_geometry_sweep(aspect, jobs)
  script = File.join(__dir__, 'resources/measures/create_custom_building_from_spec/tests/geometry_sweep.rb')
  out_dir = File.expand_path(ENV.fetch('GEOMETRY_SWEEP_DIR', 'test/reports/geometry_sweep'))
  FileUtils.rm_rf(out_dir)
  FileUtils.mkdir_p(out_dir)
  load_paths = $LOAD_PATH.join(File::PATH_SEPARATOR)

  puts "Geometry sweep: #{aspect} aspect ratios, #{jobs} shards, reports in #{out_dir}"
  exits = Parallel.map(0...jobs, in_threads: jobs) do |shard|
    csv = File.join(out_dir, "shard_#{shard}.csv")
    log = File.join(out_dir, "shard_#{shard}.log")
    system(RbConfig.ruby, '-I', load_paths, script, '--aspect', aspect, '--shard', "#{shard}/#{jobs}", '--output', csv,
           out: log, err: [:child, :out])
  end

  rows = Dir.glob(File.join(out_dir, 'shard_*.csv')).sort.flat_map { |csv| CSV.read(csv, headers: true).map(&:to_h) }
  CSV.open(File.join(out_dir, 'geometry_sweep.csv'), 'w') do |csv|
    csv << rows.first.keys unless rows.empty?
    rows.each { |row| csv << row.values }
  end
  failed = rows.reject { |row| row['result'] == 'Success' }
  unexpected = failed.reject { |row| row['known_failure'] == 'true' }
  puts "#{rows.size} forms built: #{rows.size - failed.size} succeeded, #{failed.size - unexpected.size} known failures, #{unexpected.size} unexpected failures"
  unexpected.each { |row| puts "  #{row.values_at('building_type', 'subtype', 'area', 'stories', 'aspect_ratio').join(' ')}: #{row['result']}: #{row['first_error']}" }
  crashed = exits.each_index.reject { |shard| exits[shard] || File.exist?(File.join(out_dir, "shard_#{shard}.csv")) }
  abort "Shards #{crashed.join(', ')} wrote no results; see their logs in #{out_dir}" unless crashed.empty?
  abort "#{unexpected.size} building form(s) failed the geometry stage" unless unexpected.empty?
end

desc 'Run measure tests'
namespace :unit_tests do
  filters = {
    reporting: ->(file) { file.include?('rb') },
    workflow: ->(file) { file.include?('rb') && !file.include?('upgrade') },
    upgrade: ->(file) { file.include?('rb') && file.include?('upgrade') }
  }
  run_group = lambda do |group, summary = nil|
    puts "Running all #{group} measure tests:"
    files = FileList.new(File.readlines("test/#{group}_measure_tests.txt", chomp: true))
    run_measure_tests(files.select(&filters.fetch(group)), summary: summary)
  end

  filters.each_key do |group|
    desc "Run #{group} measure tests"
    task :"#{group}_measure_tests" do
      run_group.call(group)
    end
  end

  desc 'Run all measure tests, or one group with the step summary: rake "unit_tests:measure_tests[upgrade]"'
  task :measure_tests, [:group] do |_task, args|
    groups = args[:group] ? [args[:group].to_sym] : filters.keys
    abort "Unknown measure test group '#{args[:group]}'; expected one of: #{filters.keys.join(', ')}" unless (groups - filters.keys).empty?

    puts args[:group] ? "Running #{args[:group]} measure tests with summary:" : 'Running all measure tests:'
    step_summary = ENV.fetch('GITHUB_STEP_SUMMARY', nil)
    summaries = {}
    summary_errors = []
    errors = groups.filter_map do |group|
      summaries[group] = { passes: {}, failed_count: 0, skipped_count: 0, discovered_counts: [], reported_count: 0, completed: false } if step_summary
      run_group.call(group, summaries[group])
      nil
    rescue StandardError => e
      if step_summary
        group_summary = summaries.fetch(group)
        if group_summary[:completed]
          group_errors = group_summary.fetch(:errors)
          unless group_errors.empty?
            summary_errors << "#{group}_measure_tests:\nMeasure test failures (#{group_errors.length}):\n#{group_errors.join("\n")}"
          end
        else
          summary_errors << "#{group}_measure_tests:\n#{e.message}"
        end
      end
      "#{group}_measure_tests:\n#{e.message}"
    end

    heading = "Measure test groups failed (#{errors.length})"
    details = errors.join("\n\n")
    if step_summary
      failed_count = summaries.values.sum { |summary| summary[:failed_count] }
      passed_count = summaries.values.sum { |summary| summary[:passes].values.sum(&:length) }
      skipped_count = summaries.values.sum { |summary| summary[:skipped_count] }
      counts = summaries.values.flat_map { |summary| summary[:discovered_counts] }
      total_count = counts.sum if summaries.values.all? { |summary| summary[:completed] } && counts.none?(&:nil?)
      reported_count = summaries.values.sum { |summary| summary[:reported_count] }
      unknown_count = total_count - failed_count - passed_count - skipped_count if total_count
      if total_count&.positive?
        percentages = lambda do |count|
          minimum = 100.0 * count / total_count
          if unknown_count.zero?
            format('%.2f%%', minimum)
          else
            format('%<minimum>.2f-%<maximum>.2f%%', minimum: minimum, maximum: 100.0 * (count + unknown_count) / total_count)
          end
        end
        failed_range = percentages.call(failed_count)
        passed_range = percentages.call(passed_count)
        skipped_range = percentages.call(skipped_count)
        unknown_percentage = format('%.2f%%', 100.0 * unknown_count / total_count)
      end
      File.open(step_summary, 'a') do |file|
        file.puts "Discovered tests: #{total_count || 'unavailable'}; JUnit results: #{reported_count}."
        if total_count&.positive?
          file.puts "Percentages are rounded; ranges include tests without classified outcomes as possible passes, failures, or skips.\n"
        else
          file.puts "Percentage ranges are unavailable when discovery is incomplete or no tests were discovered.\n"
        end
        file.puts "\n## Measure tests passed (#{passed_count}#{passed_range ? ", #{passed_range}" : ''})\n"
        summaries.each do |group, summary|
          next if summary[:passes].empty?

          file.puts "\n**#{group}_measure_tests:**\n\n"
          summary[:passes].each do |test_file, passes|
            file.puts "    PASS: #{test_file}"
            passes.each { |test_name| file.puts "      #{test_name}" }
          end
        end
        file.puts "\n## Measure tests failed (#{failed_count}#{failed_range ? ", #{failed_range}" : ''})\n"
        unless summary_errors.empty?
          file.puts "### Measure test groups failed (#{summary_errors.length})\n\n#{bold_group_names(summary_errors)}\n"
        end
        file.puts "\n## Measure tests skipped (#{skipped_count}#{skipped_range ? ", #{skipped_range}" : ''})\n"
        file.puts "\n## Measure tests without classified outcomes (#{unknown_count || 'unavailable'}#{unknown_percentage ? ", #{unknown_percentage}" : ''})\n"
        file.puts "\n### Discovered tests without a confirmed pass, failure, or skip\n"
        file.puts "\nThis can happen when JUnit reports are missing, incomplete, or cannot be fully read. The count is unavailable if discovery is incomplete.\n"
      end
    end
    abort "#{heading}:\n#{details}" unless errors.empty?
  end

  desc 'Run helper tests for the measure test runner'
  task :helper_tests do
    files = FileList['test/helpers/test_*.rb']
    abort 'No helper tests found matching test/helpers/test_*.rb' if files.empty?

    run_helper_tests(files)
  end
end

# defined outside the namespace block above, which RuboCop holds to 100 lines
desc 'Build every sampled building form through the geometry stage, in parallel shards: rake "unit_tests:geometry_sweep[ends,8]" (aspect ends|all, jobs)'
task 'unit_tests:geometry_sweep', [:aspect, :jobs] do |_task, args|
  run_geometry_sweep(args[:aspect] || 'ends', Integer(args[:jobs] || Parallel.processor_count))
end

desc 'Check the code for style consistency'
RuboCop::RakeTask.new(:rubocop, [:autocorrect]) do |t, args|
  # Make a folder for the output
  out_dir = '.rubocop'
  FileUtils.mkdir_p(out_dir)
  # Output both XML (CheckStyle format) and HTML
  t.options = ["--out=#{out_dir}/rubocop-results.xml", '--format=h', "--out=#{out_dir}/rubocop-results.html", '--format=offenses', "--out=#{out_dir}/rubocop-summary.txt"]
  # Safe corrections only; unsafe ones can change behavior
  t.options << '--autocorrect' if args[:autocorrect] == 'true'
  # Opt in to the formatter's future default (omit files without offenses) to silence its warning
  ENV['RUBOCOP_CHECKSTYLE_FORMATTER_OUTPUT_EMPTY_RESULT'] ||= 'false'
  t.requires = ['rubocop/formatter/checkstyle_formatter']
  t.formatters = ['RuboCop::Formatter::CheckstyleFormatter']
  # don't abort rake on failure
  t.fail_on_error = false
end

desc 'Fail if the last rubocop run found missing documentation comments'
task 'rubocop:check_docstrings' do
  report = "#{__dir__}/.rubocop/rubocop-results.xml"
  abort "#{report} not found; run `rake rubocop` first" unless File.exist?(report)

  missing = []
  REXML::Document.new(File.read(report)).elements.each('checkstyle/file') do |file|
    file.elements.each('error') do |error|
      message = error.attributes['message']
      next unless message.start_with?('Style/Documentation')

      missing << [file.attributes['name'], error.attributes['line'], message]
    end
  end
  next if missing.empty?

  missing.each do |path, line, message|
    if ENV['GITHUB_ACTIONS'] == 'true'
      puts "::error file=#{path},line=#{line}::#{message}"
    else
      puts "#{path}:#{line}: #{message}"
    end
  end
  abort "#{missing.size} missing documentation comment(s)"
end

desc 'Show the rubocop output in a web browser'
task 'rubocop:show' => [:rubocop] do
  link = "#{__dir__}/.rubocop/rubocop-results.html"
  case RbConfig::CONFIG['host_os']
  when /mswin/, /mingw/, /cygwin/
    system "start #{link}"
  when /darwin/
    system "open #{link}"
  when /linux/, /bsd/
    system "xdg-open #{link}"
  end
end
