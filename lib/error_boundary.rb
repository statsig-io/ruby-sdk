require 'json'
require_relative 'statsig_errors'

$endpoint = 'https://statsigapi.net/v1/sdk_exception'

module Statsig
  class ErrorBoundary

    def initialize(sdk_key, local_mode = false)
      @sdk_key = sdk_key
      @seen = Set.new
      @local_mode = local_mode
    end

    def capture(recover: -> {}, caller: nil)
      begin
        res = yield
      rescue StandardError, SystemStackError => e
        if e.is_a?(Statsig::UninitializedError) || e.is_a?(Statsig::ValueError)
          raise e
        end

        puts '[Statsig]: An unexpected exception occurred.'
        puts e.message
        log_exception(e, tag: caller&.to_s)
        res = recover.call
      end
      return res
    end

    MAX_MESSAGE_LENGTH = 200
    REPORT_THREAD_NAME = 'statsig-error-report'.freeze

    # Some exception messages embed the input: json < 2.10 ends ParserError#message with
    # "at '<rest of the document>'". Returns a copy without the document and at most
    # MAX_MESSAGE_LENGTH long, keeping the class and backtrace.
    def self.with_short_message(exception)
      original = exception.message.to_s
      message = original
      message = message.split(" at '", 2).first if exception.is_a?(JSON::ParserError)
      message = message[0, MAX_MESSAGE_LENGTH]
      return exception if message == original

      short = exception.exception(message)
      short.set_backtrace(exception.backtrace) if exception.backtrace
      short
    end

    # Reports on a background thread so callers (initialize, config sync, flush) never wait
    # on, or fail because of, the sdk_exception request.
    def log_exception_async(exception, tag: nil, extra: {}, force: false)
      return if @local_mode
      return if @seen.include?(exception.class.name) && !force

      thread = Thread.new do
        begin
          log_exception(exception, tag: tag, extra: extra, force: force)
        rescue Exception # rubocop:disable Lint/RescueException
          # Best effort only. This also covers non-StandardError exceptions such as WebMock's
          # NetConnectNotAllowedError, which Thread.abort_on_exception would re-raise in the app.
        end
      end
      thread.name = REPORT_THREAD_NAME
      thread
    rescue StandardError
      # e.g. ThreadError when the process cannot create more threads. Reporting is optional.
      nil
    end

    def log_exception(exception, tag: nil, extra: {}, force: false)
      if @local_mode
        return
      end
      name = exception.class.name
      if @seen.include?(name) && !force
        return
      end

      @seen << name
      meta = Statsig.get_statsig_metadata
      http = HTTP.headers(
        {
          'STATSIG-API-KEY' => @sdk_key,
          'STATSIG-SDK-TYPE' => meta['sdkType'],
          'STATSIG-SDK-VERSION' => meta['sdkVersion'],
          'STATSIG-SDK-LANGUAGE-VERSION' => meta['languageVersion'],
          'Content-Type' => 'application/json; charset=UTF-8'
        }).accept(:json)
      body = {
        'exception' => name,
        'info' => {
          'trace' => exception.backtrace.to_s,
          'message' => exception.message
        }.to_s,
        'statsigMetadata' => meta,
        'tag' => tag,
        'extra' => extra
      }
      http.post($endpoint, body: JSON.generate(body))
    rescue StandardError
      return
    end
  end
end
