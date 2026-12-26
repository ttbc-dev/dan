# frozen_string_literal: true

require "rake/testtask"
require "rbconfig"

Rake::TestTask.new(:test) do |t|
  t.libs << "lib" << "test"
  t.test_files = FileList["test/test_*.rb"]
end

desc "Syntax-check every shipped Ruby file (ruby -c)"
task :syntax do
  files = FileList["lib/**/*.rb", "exe/*", "test/**/*.rb", "experiments/**/*.rb", "Rakefile", "Gemfile", "*.gemspec"]
  files.each do |file|
    sh(RbConfig.ruby, "-c", file)
  end
end

desc "Run all required checks (syntax + tests)"
task check: [:syntax, :test]

task default: :check
