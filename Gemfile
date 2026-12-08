source "http://www.rubygems.org"

gemspec

# CI sets STATSIG_TEST_JSON_VERSION to test against a specific json gem version.
json_version = ENV['STATSIG_TEST_JSON_VERSION'].to_s.strip
gem 'json', json_version unless json_version.empty?

# CI sets STATSIG_TEST_HTTP_VERSION to test against a specific http gem version.
http_version = ENV['STATSIG_TEST_HTTP_VERSION'].to_s.strip
gem 'http', http_version unless http_version.empty?

# http 6 no longer pulls in rake transitively (via llhttp-ffi), so `bundle exec rake` needs it here.
gem 'rake'
