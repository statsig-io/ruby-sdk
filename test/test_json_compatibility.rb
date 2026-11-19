require_relative 'test_helper'
require 'minitest/autorun'
require 'spy'
require 'statsig'
require 'webmock/minitest'

# STADXP-960: behavior that must hold on both json 2.x and json 3.x.
class TestJsonCompatibility < BaseTest
  suite :TestJsonCompatibility

  DCS_FIXTURE = File.read("#{__dir__}/data/download_config_specs.json")
  NO_SYNC = { disable_rulesets_sync: true, disable_idlists_sync: true }.freeze

  def setup
    super
    WebMock.enable!
    WebMock.disable_net_connect! # other suites can leave real connections enabled
    @logged_events = []
    stub_request(:post, 'https://statsigapi.net/v1/get_id_lists').to_return(status: 200, body: '{}')
    stub_request(:post, 'https://statsigapi.net/v1/log_event').to_return do |req|
      body = Zlib::GzipReader.new(StringIO.new(req.body)).read.force_encoding(Encoding::UTF_8)
      @logged_events.concat(JSON.parse(body, allow_duplicate_key: true)['events'])
      { status: 200 }
    end
  end

  def teardown
    Statsig.shutdown
    super
    WebMock.reset!
    WebMock.disable!
  end

  # --- config spec parse failures --------------------------------------------------------

  def test_initialize_does_not_raise_when_sdk_exception_is_unstubbed
    # Customer test suites commonly stub only the config download, sometimes with an empty body.
    # (ErrorBoundaryTest covers the report thread itself, including Thread.abort_on_exception.)
    stub_download_config_specs.to_return(status: 200, body: '')

    Statsig.initialize('secret-key', StatsigOptions.new(**NO_SYNC))
    details = Statsig.get_initialization_details

    refute(details[:configSpecReady])
    assert_kind_of(JSON::ParserError, details[:failureDetails][:exception])
  end

  def test_initialize_does_not_wait_for_the_sdk_exception_request
    release = Queue.new
    stub_download_config_specs.to_return(status: 200, body: '')
    stub_request(:post, 'https://statsigapi.net/v1/sdk_exception').to_return { release.pop; { status: 200 } }

    init = Thread.new { Statsig.initialize('secret-key', StatsigOptions.new(**NO_SYNC)) }

    refute_nil(init.join(10), 'initialize blocked on the sdk_exception request')
  ensure
    release << true
  end

  def test_error_callback_receives_parse_exceptions_during_initialize
    stub_download_config_specs.to_return(status: 200, body: '{not json')
    stub_request(:post, 'https://statsigapi.net/v1/sdk_exception').to_return(status: 200)
    errors = []

    Statsig.initialize('secret-key', StatsigOptions.new(**NO_SYNC), ->(e) { errors << e })

    assert_equal(1, errors.size)
    assert_kind_of(JSON::ParserError, errors.first)
  end

  def test_error_callback_is_not_called_for_parse_failures_during_background_sync
    dcs_calls = 0
    stub_download_config_specs.to_return do
      dcs_calls += 1
      { status: 200, body: dcs_calls == 1 ? DCS_FIXTURE : '{not json' }
    end
    stub_request(:post, 'https://statsigapi.net/v1/sdk_exception').to_return(status: 200)
    errors = []

    Statsig.initialize('secret-key', StatsigOptions.new(rulesets_sync_interval: 0.2, disable_idlists_sync: true), ->(e) { errors << e })
    wait_for(timeout: 5) { dcs_calls >= 3 }

    assert_empty(errors)
    assert(Statsig.check_gate(StatsigUser.new({ 'userID' => 'u' }), 'always_on_gate')) # last good specs kept
  end

  def test_responses_without_updates_are_not_reported
    stub_download_config_specs.to_return(status: 200, body: JSON.generate({ has_updates: false }))
    report_spy = Spy.on_instance_method(Statsig::ErrorBoundary, :log_exception_async)
    errors = []

    Statsig.initialize('secret-key', StatsigOptions.new(**NO_SYNC), ->(e) { errors << e })

    assert_empty(errors)
    assert_empty(report_spy.calls)
  ensure
    report_spy&.unhook
  end

  def test_invalid_bootstrap_values_are_logged_briefly_and_network_is_used
    stub_download_config_specs.to_return(status: 200, body: DCS_FIXTURE)
    stub_request(:post, 'https://statsigapi.net/v1/sdk_exception').to_return(status: 200)
    truncated_bootstrap = DCS_FIXTURE[0..-20] # json < 2.10 would put the rest of it in the message

    out, _err = capture_io do
      Statsig.initialize('secret-key', StatsigOptions.new(bootstrap_values: truncated_bootstrap, **NO_SYNC))
    end

    line = out.lines.find { |l| l.start_with?('[Statsig]: Failed to process bootstrap_values: ') }
    refute_nil(line, out)
    assert_operator(line.length, :<, 300)
    details = Statsig.get_initialization_details
    assert(details[:configSpecReady])
    assert_nil(details[:failureDetails]) # the network succeeded, so initialization did not fail
    assert(Statsig.check_gate(StatsigUser.new({ 'userID' => 'u' }), 'always_on_gate'))
  end

  def test_invalid_bootstrap_values_are_in_failure_details_without_a_network_fallback
    capture_io do
      Statsig.initialize('secret-key', StatsigOptions.new(local_mode: true, bootstrap_values: '{not json'))
    end
    details = Statsig.get_initialization_details

    refute(details[:configSpecReady])
    assert_equal('PARSE_RESPONSE_ERROR', details[:failureDetails][:reason])
    assert_kind_of(JSON::ParserError, details[:failureDetails][:exception])
  end

  # --- duplicate keys (json 3 rejects them by default) -----------------------------------

  def test_user_with_duplicate_keys_keeps_the_last_value
    # Duplicate keys are handled by allow_duplicate_key: true, not by the BINARY-string fallback.
    fallback_spy = Spy.on(Statsig::HashUtils, :binary_strings_as_utf8)
    user = nil
    out, _err = capture_io do
      user = StatsigUser.new({ 'userID' => 'u', 'custom' => { 'plan' => 'free', :plan => 'pro' } })
    end

    assert_equal({ 'plan' => 'pro' }, user.custom)
    refute_match(/Failed to clone user hash/, out)
    assert_empty(fallback_spy.calls)
  ensure
    fallback_spy&.unhook
  end

  def test_duplicate_keys_do_not_drop_logged_events
    stub_download_config_specs.to_return(status: 200, body: DCS_FIXTURE)
    Statsig.initialize('secret-key', StatsigOptions.new(**NO_SYNC))
    good_user = StatsigUser.new({ 'userID' => 'good' })
    dup_user = StatsigUser.new({ 'userID' => 'dup' })
    dup_user.custom = { 'tier' => 1, :tier => 2 }
    # Duplicate keys are handled by allow_duplicate_key: true, not by the BINARY-string fallback.
    fallback_spy = Spy.on(Statsig::HashUtils, :binary_strings_as_utf8)

    Statsig.check_gate(good_user, 'always_on_gate')
    Statsig.check_gate(dup_user, 'always_on_gate')
    Statsig.log_event(good_user, 'purchase', nil, { 'sku' => 'a', :sku => 'b' })
    Statsig.shutdown

    names = @logged_events.map { |e| e['eventName'] }
    assert_equal(2, names.count('statsig::gate_exposure'))
    assert_includes(names, 'purchase')
    assert_empty(fallback_spy.calls)
  ensure
    fallback_spy&.unhook
  end

  def test_event_batch_that_cannot_be_serialized_is_logged_not_silent
    stub_download_config_specs.to_return(status: 200, body: DCS_FIXTURE)
    stub_request(:post, 'https://statsigapi.net/v1/sdk_exception').to_return(status: 200)
    Statsig.initialize('secret-key', StatsigOptions.new(**NO_SYNC))
    user = StatsigUser.new({ 'userID' => 'u' })

    out, _err = capture_io do
      Statsig.log_event(user, 'bad_event', nil, { 'bytes' => "\xFF".dup.force_encoding('UTF-8') })
      Statsig.shutdown
    end
    Thread.list.each { |t| t.join(5) if t.name == Statsig::ErrorBoundary::REPORT_THREAD_NAME }

    assert_match(/\[Statsig\]: Failed to log events: /, out)
    assert_requested(:post, 'https://statsigapi.net/v1/sdk_exception') do |req|
      JSON.parse(req.body)['tag'] == 'statsig::log_event_unexpected_error'
    end
  end

  # --- BINARY strings (json 3.1 rejects non-ASCII ones; json 2 read them as UTF-8) ------------

  def test_binary_user_agent_from_puma_is_kept_and_logged
    stub_download_config_specs.to_return(status: 200, body: DCS_FIXTURE)
    Statsig.initialize('secret-key', StatsigOptions.new(**NO_SYNC))
    puma_user_agent = "Mozilla/5.0 Caf\xC3\xA9-App".b # Puma passes header values as ASCII-8BIT

    visitor = nil
    out, _err = capture_io do
      visitor = StatsigUser.new({ 'userID' => 'visitor', 'userAgent' => puma_user_agent })
      Statsig.check_gate(StatsigUser.new({ 'userID' => 'good' }), 'always_on_gate')
      Statsig.check_gate(visitor, 'always_on_gate')
      Statsig.shutdown
    end

    refute_match(/Failed to/, out)
    assert_equal("Mozilla/5.0 Café-App", visitor.user_agent)
    exposures = @logged_events.select { |e| e['eventName'] == 'statsig::gate_exposure' }
    assert_equal(2, exposures.size)
    assert_includes(exposures.map { |e| e.dig('user', 'userAgent') }, "Mozilla/5.0 Café-App")
  end

  def test_binary_strings_set_after_construction_do_not_drop_the_batch
    stub_download_config_specs.to_return(status: 200, body: DCS_FIXTURE)
    Statsig.initialize('secret-key', StatsigOptions.new(**NO_SYNC))
    user = StatsigUser.new({ 'userID' => 'u' })
    user.custom = { 'city' => "M\xC3\xBCnchen".b } # setters skip the clone in StatsigUser.new

    out, _err = capture_io do
      Statsig.log_event(user, 'visited', nil, { 'referrer' => "caf\xC3\xA9".b, "gr\xC3\xB6\xC3\x9Fe".b => 'L' })
      Statsig.shutdown
    end

    refute_match(/Failed to log events/, out)
    visited = @logged_events.find { |e| e['eventName'] == 'visited' }
    refute_nil(visited)
    assert_equal("München", visited.dig('user', 'custom', 'city'))
    assert_equal("café", visited.dig('metadata', 'referrer'))
    assert_equal('L', visited.dig('metadata', "größe")) # BINARY keys are converted too
  end
end
