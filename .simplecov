# frozen_string_literal: true

SimpleCov.skip ".bundle/"
SimpleCov.skip "vendor/"
SimpleCov.skip "spec/"
SimpleCov.skip "lib/http/2/base64"
SimpleCov.enable_coverage :branch
SimpleCov.command_name "#{RUBY_ENGINE}-#{RUBY_VERSION}"
SimpleCov.coverage_dir ENV.fetch("COVERAGE_DIR") { "coverage/#{RUBY_ENGINE}-#{RUBY_VERSION}" }
