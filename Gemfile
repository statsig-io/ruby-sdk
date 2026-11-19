source "http://www.rubygems.org"

gemspec

# CI sets STATSIG_TEST_JSON_VERSION to test against a specific json gem version.
json_version = ENV['STATSIG_TEST_JSON_VERSION'].to_s.strip
gem 'json', json_version unless json_version.empty?
