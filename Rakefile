# frozen_string_literal: true

require "English"
require "bundler/gem_tasks"
require "open3"
require "rdoc/task"

require_relative "tasks/generate_huffman_table"

RUBY_MAJOR_MINOR = RUBY_VERSION.split(".").first(2).join(".")

require "rake/testtask"
Rake::TestTask.new(:spec) do |t|
  t.libs << "spec"
  t.test_files = FileList["spec/**/*_spec.rb"].exclude("spec/hpack_test_spec.rb")
  t.warning = false
end

Rake::TestTask.new(:hpack) do |t|
  ENV["RUBYOPT"] = nil # disable RBS, without this the time to run these balloons to >10m!
  t.libs << "spec"
  t.test_files = FileList["spec/hpack_test_spec.rb"]
  t.warning = false
end

task :prepare_hpack do
  system("git clone --depth 1 https://github.com/http2jp/hpack-test-case.git spec/hpack-test-case")
end

begin
  require "rubocop/rake_task"
  desc "Run rubocop"
  RuboCop::RakeTask.new
rescue LoadError
end

RDoc::Task.new do |rdoc|
  rdoc.rdoc_dir = "rdoc"
  rdoc.options.push("--main", "README.md")
  rdoc.rdoc_files.add %w[README.md CHANGELOG.md lib/**/*.rb]
end

class BadgeFormatter
  def initialize(output = nil)
    @output = output || $stdout
  end

  BADGES = {
    "total" => [:line, "total"],
    "branch" => [:branch, "branch"]
  }.freeze

  def format(result)
    BADGES.each do |name, (criterion, title)|
      stats = result.coverage_statistics[criterion]
      next unless stats

      # a new image per badge, as images accumulate svg content
      image = RepoSmallBadge::Image.new(
        {
          output_path: SimpleCov.coverage_dir,
          value_color: badge_color(result, criterion)
        }
      )
      image.badge(name, title, "#{stats.percent.round(0)}%")
    end
  end

  private

  def badge_color(result, criterion)
    thresholds = SimpleCov.minimum_coverage.slice(criterion)

    return "#808080" if thresholds.empty?

    if SimpleCov::CoverageViolations.minimum_overall(result, thresholds).any?
      "#ff0000"
    else
      "#ffffcc" # green
    end
  end
end

namespace :coverage do
  desc "Aggregates coverage reports"
  task :report do
    next unless ENV.key?("CI")

    require "simplecov"
    require "repo_small_badge"

    puts Dir["coverage/**/.resultset.json"].inspect
    SimpleCov.collate(Dir["coverage/**/.resultset.json"]) do
      skip ".bundle/"
      skip "vendor/"
      skip "spec/"
      skip "lib/http/2/base64"
      minimum_coverage 93
      formatter SimpleCov::Formatter::MultiFormatter.new(
        [
          SimpleCov::Formatter::HTMLFormatter,
          BadgeFormatter
        ]
      )
    end
  end
end

desc "install h2spec"
task :h2spec_install do
  platform = case RUBY_PLATFORM
             when /darwin/
               "h2spec_darwin_amd64.tar.gz"
             when /cygwin|mswin|mingw|bccwin|wince|emx/
               "h2spec_windows_amd64.zip"
             else
               "h2spec_linux_amd64.tar.gz"
             end
  # uri = "https://github.com/summerwind/h2spec/releases/download/v2.3.0/#{platform}"

  tar_location = File.join(__dir__, "h2spec-releases", platform)
  # require "net/http"
  # File.open(tar_location, "wb") do |file|
  #   response = nil
  #   loop do
  #     uri = URI(uri)
  #     http = Net::HTTP.new(uri.host, uri.port)
  #     http.use_ssl = true
  #     # http.set_debug_output($stderr)
  #     response = http.get(uri.request_uri)
  #     break unless response.is_a?(Net::HTTPRedirection)

  #     uri = response["location"]
  #   end
  #   file.write(response.body)
  # end

  case RUBY_PLATFORM
  when /cygwin|mswin|mingw|bccwin|wince|emx/
    puts "Hi, you're on Windows, please unzip this file: #{tar_location}"
  when /darwin/
    system("gunzip -c #{tar_location} | tar -xvzf -")
  else
    system("tar -xvzf #{tar_location} h2spec")
  end
  # FileUtils.rm(tar_location)
end

desc "run h2spec"
task :h2spec do
  h2spec = File.join(__dir__, "h2spec")
  unless File.exist?(h2spec)
    abort 'Please install h2spec first.\n' \
          'Run "rake h2spec_install",\n' \
          "Or Download the binary from https://github.com/summerwind/h2spec/releases"
  end

  server_pid = Process.spawn({ "RUBYOPT" => nil }, "ruby example/server.rb -p 9000", out: File::NULL)
  sleep RUBY_ENGINE == "ruby" ? 5 : 20
  system("#{h2spec} -p 9000 -o 2 --strict")
  Process.kill("TERM", server_pid)
  exit($CHILD_STATUS.exitstatus)
end

default_tasks = %i[spec]
default_tasks << :rubocop if defined?(RuboCop) && RUBY_ENGINE == "ruby"
default_tasks += %i[prepare_hpack hpack h2spec_install h2spec] if ENV.key?("CI")
task default: default_tasks
task all: default_tasks
