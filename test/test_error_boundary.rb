require_relative 'test_helper'
require 'minitest'
require 'minitest/autorun'
require 'statsig'
require 'webmock/minitest'

class ErrorBoundaryTest < BaseTest
  suite :ErrorBoundaryTest

  def before_setup
    super
    stub_request(:post, 'https://statsigapi.net/v1/sdk_exception').to_return(status: 200)
  end

  def setup
    super
    WebMock.enable!
    @boundary = Statsig::ErrorBoundary.new("secret-key", false)
  end

  def teardown
    super
    WebMock.reset!
    WebMock.disable!
  end

  def test_recovers_from_errors
    recovered = false
    @boundary.capture(recover: -> { recovered = true }) do
      raise "Bad"
    end

    assert(recovered)
  end

  def test_logs_to_correct_endpoint
    @boundary.capture() do 
      raise "Bad" 
    end
    meta = Statsig.get_statsig_metadata
    assert_requested(:post, 'https://statsigapi.net/v1/sdk_exception', :headers => {
      "statsig-api-key" => 'secret-key',
      "statsig-sdk-type" => meta['sdkType'],
      "statsig-sdk-version" => meta['sdkVersion'],
      "statsig-sdk-language-version" => meta['languageVersion']
    }, :times => 1)
  end

  def test_logs_error_details
    err = RuntimeError.new("Bad")
    @boundary.capture() do
      raise err
    end
    assert_requested(:post, 'https://statsigapi.net/v1/sdk_exception', :times => 1) do |req|
      body = JSON.parse(req.body)
      assert_equal("RuntimeError", body["exception"])
      assert(body["info"].include?(err.message))
      err.backtrace.each { |i|
        assert(body["info"].include?(i))
      }
    end
  end

  def test_logs_statsig_meta
    @boundary.capture() do
      raise "Bad"
    end
    assert_requested(:post, 'https://statsigapi.net/v1/sdk_exception', :times => 1) do |req|
      body = JSON.parse(req.body)
      assert_equal(Statsig.get_statsig_metadata, body["statsigMetadata"])
    end
  end

  def test_does_not_log_dupes
    @boundary.capture() do 
      raise "Bad" 
    end
    @boundary.capture() do
      raise "Bad"
    end
    assert_requested(:post, 'https://statsigapi.net/v1/sdk_exception', :times => 1)
  end

  def test_does_not_catch_intended
    assert_raises(Interrupt) { @boundary.capture() do raise Interrupt.new end }
    assert_raises(Statsig::UninitializedError) { @boundary.capture() do raise Statsig::UninitializedError.new end }
    assert_raises(Statsig::ValueError) { @boundary.capture() do raise Statsig::ValueError.new end }
    assert_requested(:post, 'https://statsigapi.net/v1/sdk_exception', :times => 0)
  end

  def test_returns_successful_result
    res = @boundary.capture() do
      return "success"
    end
    assert_equal("success", res)
  end

  def test_returns_recovered_result
    res = @boundary.capture(recover: -> { "recovered" }) do
      raise "Bad"
    end
    assert_equal("recovered", res)
  end

  def test_returns_nil_by_default
    res = @boundary.capture() do 
      raise "Bad"
    end
    assert_nil(res)
  end

  def test_log_exception_async_reports_in_background
    thread = @boundary.log_exception_async(StandardError.new('Bad'), tag: 'test')

    refute_nil(thread.join(5), 'report thread did not finish')
    assert_requested(:post, 'https://statsigapi.net/v1/sdk_exception', :times => 1) do |req|
      JSON.parse(req.body)['tag'] == 'test'
    end
  end

  def test_log_exception_async_does_not_wait_for_the_request
    release = Queue.new
    stub_request(:post, 'https://statsigapi.net/v1/sdk_exception').to_return { release.pop; { status: 200 } }

    caller_thread = Thread.new { @boundary.log_exception_async(StandardError.new('Bad')) }

    refute_nil(caller_thread.join(5), 'log_exception_async blocked on the sdk_exception request')
  ensure
    release << true
    caller_thread&.value&.join(5)
  end

  def test_log_exception_async_never_raises_into_the_app
    WebMock.reset!
    WebMock.disable_net_connect! # an unstubbed sdk_exception raises NetConnectNotAllowedError (an Exception)
    abort_on_exception = Thread.abort_on_exception
    Thread.abort_on_exception = true # would re-raise a dying thread's exception in the main thread

    thread = @boundary.log_exception_async(StandardError.new('Bad'))

    refute_nil(thread.join(5), 'report thread did not finish')
    assert_equal(false, thread.status) # finished normally: nothing escaped the thread
  ensure
    Thread.abort_on_exception = abort_on_exception
  end

  def test_log_exception_async_skips_exceptions_already_reported
    @boundary.log_exception_async(StandardError.new('Bad')).join(5)

    assert_nil(@boundary.log_exception_async(StandardError.new('Bad again')))
    assert_requested(:post, 'https://statsigapi.net/v1/sdk_exception', :times => 1)
  end

  def test_log_exception_async_is_a_no_op_in_local_mode
    boundary = Statsig::ErrorBoundary.new('secret-key', true)

    assert_nil(boundary.log_exception_async(StandardError.new('Bad')))
    assert_not_requested(:post, 'https://statsigapi.net/v1/sdk_exception')
  end

  def test_with_short_message_truncates_and_keeps_class_and_backtrace
    long = begin
      raise JSON::ParserError, 'x' * 1_000
    rescue JSON::ParserError => e
      e
    end

    short = Statsig::ErrorBoundary.with_short_message(long)

    assert_instance_of(JSON::ParserError, short)
    assert_equal(Statsig::ErrorBoundary::MAX_MESSAGE_LENGTH, short.message.length)
    assert_equal(long.backtrace, short.backtrace)
  end

  def test_with_short_message_returns_short_exceptions_unchanged
    error = StandardError.new('short')

    assert_same(error, Statsig::ErrorBoundary.with_short_message(error))
  end

  def test_log_exception_async_returns_nil_when_no_thread_can_be_created
    # Stubs Thread.new for the whole process, so keep the window to this single call.
    thread_spy = Spy.on(Thread, :new).and_raise(ThreadError, "can't create Thread: Resource temporarily unavailable")

    assert_nil(@boundary.log_exception_async(StandardError.new('Bad')))
  ensure
    thread_spy&.unhook
  end

  def test_log_exception_async_names_its_thread
    thread = @boundary.log_exception_async(StandardError.new('Bad'))

    assert_equal(Statsig::ErrorBoundary::REPORT_THREAD_NAME, thread.name)
    thread.join(5)
  end

  def test_with_short_message_drops_the_document_from_old_json_parser_errors
    # json < 2.10 ends the message with the rest of the document, e.g. a config payload.
    error = JSON::ParserError.new(%q(767: unexpected token at '{"feature_gates":{"vip":{"values":["ceo@example.com"]}}}'))

    short = Statsig::ErrorBoundary.with_short_message(error)

    assert_equal('767: unexpected token', short.message)
    assert_instance_of(JSON::ParserError, short)
  end
end
