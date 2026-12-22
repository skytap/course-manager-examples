require 'minitest/autorun'
require 'tempfile'
require 'stringio'
require_relative 'template_region_migrator'

# Run with: ruby template_region_migrator_test.rb
module RegionMigration
  module TestHelpers
    Resp = ApiClient::Response

    def resp(status, body = nil, headers = {})
      body = body.to_json if body.is_a?(Hash) || body.is_a?(Array)
      Resp.new(status, body, headers, 'X', nil)
    end

    def mapping
      Mapping.new(source_skytap_id: 'src1', destination_skytap_id: 'dst1', destination_name: 'Dest One')
    end

    def transport = (@transport ||= FakeTransport.new)

    def stub_http(script)
      transport.script = script
      transport.requests.clear
      yield transport.requests
    end

    def http_resp(code, body = '', headers = {}) = FakeTransport::Reply.new(code.to_s, body, headers)

    def build_client(base_url: 'https://cm.example.com', token: 't', secret: 's', **opts)
      ApiClient.new(base_url: base_url, token: token, secret: secret, transport: transport, **opts)
    end
  end

  # Stands in for Net::HTTP: replays scripted responses (or raises scripted exceptions) and records requests.
  class FakeTransport
    Reply = Struct.new(:code, :body, :headers) { def each_header = headers.each }

    attr_reader :requests
    attr_writer :script

    def initialize
      @requests = []
      @script = []
    end

    def start(host, port, **opts)
      @target = { host: host, port: port, opts: opts }
      yield self
    end

    def request(req)
      @requests << @target.merge(req: req)
      step = @script.shift
      raise step if step.is_a?(Exception)

      step
    end
  end

  # Scripted client: returns queued responses per verb and records calls.
  class FakeClient
    attr_reader :calls

    def initialize(post: [], delete: [], get: [])
      @queues = { post: post, delete: delete, get: get }
      @calls = []
    end

    def post(path, body)
      @calls << [:post, path, body]
      next_response(:post)
    end

    def delete(path)
      @calls << [:delete, path]
      next_response(:delete)
    end

    def get(path)
      @calls << [:get, path]
      next_response(:get)
    end

    def verbs = @calls.map(&:first)

    private

    def next_response(verb)
      step = @queues.fetch(verb).shift
      raise step if step.is_a?(Exception)

      step or raise "no scripted #{verb} response left"
    end
  end

  class ApiClientTest < Minitest::Test
    include TestHelpers

    def setup
      @sleeps = []
      @original_stderr = $stderr
      $stderr = @stderr = StringIO.new
      @client = build_client(token: 'tok', secret: 'sec', sleeper: ->(s) { @sleeps << s })
    end

    def teardown
      $stderr = @original_stderr
    end

    def test_retry_is_logged_to_stderr
      stub_http([http_resp(429), http_resp(423), http_resp(200)]) { @client.get('/api/v2/courses') }

      lines = @stderr.string.lines
      assert_equal 2, lines.size
      assert_includes lines[0], 'GET /api/v2/courses returned HTTP 429; retrying in 1.0s (attempt 1 of 5)'
      assert_includes lines[1], 'HTTP 423; retrying in 2.0s (attempt 2 of 5)'
    end

    def test_no_log_without_retry
      stub_http([http_resp(200)]) { @client.get('/x') }
      assert_empty @stderr.string
    end

    def test_attempts_are_recorded_on_the_response
      stub_http([http_resp(200)]) { assert_equal 1, @client.get('/x').attempts }
      stub_http([http_resp(429), http_resp(200)]) { assert_equal 2, @client.get('/x').attempts }
      stub_http(Array.new(5) { http_resp(429) }) { assert_equal 5, @client.get('/x').attempts }
    end

    def test_get_sends_basic_auth_and_parses_response
      stub_http([http_resp(200, '{"a":1}', { 'x-request-id' => 'r1' })]) do |requests|
        response = @client.get('/api/v2/courses')

        assert_equal 200, response.status
        assert_equal({ 'a' => 1 }, response.json)
        assert_equal 'r1', response.headers['x-request-id']
        req = requests.first
        assert_equal 'cm.example.com', req[:host]
        assert_equal 443, req[:port]
        assert_equal true, req[:opts][:use_ssl]
        assert_equal "Basic #{['tok:sec'].pack('m0')}", req[:req]['Authorization']
        assert_equal '/api/v2/courses', req[:req].path
      end
    end

    def test_post_sends_json_body
      stub_http([http_resp(201)]) do |requests|
        @client.post('/x', { skytap_id: 'a' })

        req = requests.first[:req]
        assert_equal 'application/json', req['Content-Type']
        assert_equal '{"skytap_id":"a"}', req.body
        assert_equal 'POST', req.method
      end
    end

    def test_delete_uses_delete_verb
      stub_http([http_resp(202)]) do |requests|
        @client.delete('/x')
        assert_equal 'DELETE', requests.first[:req].method
      end
    end

    def test_absolute_url_is_used_as_is
      stub_http([http_resp(200)]) do |requests|
        @client.get('https://other.example.com/api/v2/courses?page=2')

        assert_equal 'other.example.com', requests.first[:host]
        assert_equal '/api/v2/courses?page=2', requests.first[:req].path
      end
    end

    def test_plain_http_does_not_use_ssl
      client = build_client(base_url: 'http://localhost:3000')
      stub_http([http_resp(200)]) do |requests|
        client.get('/x')

        assert_equal false, requests.first[:opts][:use_ssl]
        assert_equal 3000, requests.first[:port]
      end
    end

    def test_network_errors_are_wrapped
      [SocketError.new('dns'), Errno::ECONNREFUSED.new, IOError.new('io'),
       Timeout::Error.new('slow'), OpenSSL::SSL::SSLError.new('tls')].each do |error|
        stub_http([error]) do
          raised = assert_raises(NetworkError) { @client.get('/x') }
          assert_includes raised.message, 'GET https://cm.example.com/x failed'
          assert_includes raised.message, error.class.name
        end
      end
    end

    def test_network_errors_are_not_retried
      stub_http([SocketError.new('dns'), http_resp(200)]) do |requests|
        assert_raises(NetworkError) { @client.get('/x') }
        assert_equal 1, requests.size
        assert_empty @sleeps
      end
    end

    def test_non_retryable_statuses_return_immediately
      [200, 201, 202, 303, 400, 401, 403, 404, 408, 422, 500, 501, 502, 503, 504, 599].each do |status|
        stub_http([http_resp(status)]) do |requests|
          assert_equal status, @client.post('/x', {}).status
          assert_equal 1, requests.size
        end
      end
      assert_empty @sleeps
    end

    def test_retries_429_then_succeeds_with_exponential_backoff
      stub_http([http_resp(429), http_resp(429), http_resp(200)]) do |requests|
        assert_equal 200, @client.get('/x').status
        assert_equal 3, requests.size
      end
      assert_equal [1.0, 2.0], @sleeps
    end

    def test_5xx_is_not_retried_on_any_verb
      [500, 502, 503, 504].each do |status|
        [-> { @client.get('/x') }, -> { @client.post('/x', {}) }, -> { @client.delete('/x') }].each do |call|
          stub_http([http_resp(status), http_resp(200)]) do |requests|
            assert_equal status, call.call.status
            assert_equal 1, requests.size
          end
        end
      end
      assert_empty @sleeps
    end

    def test_retries_post_on_429
      stub_http([http_resp(429), http_resp(429), http_resp(201)]) do |requests|
        assert_equal 201, @client.post('/x', {}).status
        assert_equal 3, requests.size
      end
      assert_equal [1.0, 2.0], @sleeps
    end

    def test_delete_retries_423
      stub_http([http_resp(423), http_resp(423), http_resp(202)]) do |requests|
        assert_equal 202, @client.delete('/x').status
        assert_equal 3, requests.size
      end
      assert_equal [1.0, 2.0], @sleeps
    end

    def test_delete_retries_mixed_423_and_429
      stub_http([http_resp(429), http_resp(423), http_resp(404)]) do
        assert_equal 404, @client.delete('/x').status
      end
      assert_equal [1.0, 2.0], @sleeps
    end

    def test_gives_up_after_max_attempts_and_returns_last_response
      script = Array.new(10) { http_resp(429, '{"n":1}') }
      stub_http(script) do |requests|
        response = @client.get('/x')

        assert_equal 429, response.status
        assert_equal ApiClient::MAX_ATTEMPTS, requests.size
      end
      assert_equal [1.0, 2.0, 4.0, 8.0], @sleeps
      assert_equal ApiClient::MAX_ATTEMPTS - 1, @sleeps.size
    end

    def test_final_response_after_exhaustion_is_the_last_one_received
      stub_http([http_resp(429), http_resp(429), http_resp(429), http_resp(429), http_resp(423, '{"n":5}')]) do
        response = @client.get('/x')

        assert_equal 423, response.status
        assert_equal({ 'n' => 5 }, response.json)
        assert_equal 5, response.attempts
      end
    end

    def test_numeric_retry_after_is_honored
      stub_http([http_resp(423, '', { 'retry-after' => '30' }), http_resp(202)]) do
        @client.delete('/x')
      end
      assert_equal [30], @sleeps
    end

    def test_retry_after_zero_waits_the_minimum
      stub_http([http_resp(429, '', { 'retry-after' => '0' }), http_resp(200)]) { @client.get('/x') }
      assert_equal [ApiClient::MIN_BACKOFF], @sleeps
    end

    def test_retry_after_is_capped
      stub_http([http_resp(429, '', { 'retry-after' => '3600' }), http_resp(200)]) { @client.get('/x') }
      assert_equal [ApiClient::MAX_BACKOFF], @sleeps
    end

    def test_non_numeric_retry_after_falls_back_to_backoff
      ['Wed, 21 Oct 2026 07:28:00 GMT', 'soon', '', '-5', '1.5'].each do |value|
        @sleeps.clear
        stub_http([http_resp(429, '', { 'retry-after' => value }), http_resp(200)]) { @client.get('/x') }
        assert_equal [1.0], @sleeps, "Retry-After #{value.inspect}"
      end
    end

    def test_backoff_is_capped_at_max
      delays = (1..9).map { |attempt| @client.send(:retry_delay, resp(429), attempt) }
      assert_equal [1.0, 2.0, 4.0, 8.0, 16.0, 32.0, 60.0, 60.0, 60.0], delays
    end

    def test_default_sleeper_calls_sleep
      client = build_client
      slept = []
      client.define_singleton_method(:sleep) { |s| slept << s }
      stub_http([http_resp(429), http_resp(200)]) { client.get('/x') }
      assert_equal [1.0], slept
    end

  end

  class ResponseTest < Minitest::Test
    include TestHelpers

    def test_json_parses_valid_body
      assert_equal({ 'a' => 1 }, resp(200, '{"a":1}').json)
    end

    def test_json_nil_for_nil_empty_or_invalid_body
      assert_nil resp(200, nil).json
      assert_nil resp(200, '').json
      assert_nil resp(200, '<html>').json
    end
  end

  class CourseTemplateIndexTest < Minitest::Test
    include TestHelpers

    def courses(*pairs)
      { 'items' => pairs.map { |id, ids| { 'id' => id, 'skytap_templates' => ids.map { |t| { 'skytap_id' => t } } } } }
    end

    def test_indexes_only_wanted_templates_across_pages
      client = FakeClient.new(get: [
        resp(200, courses(['c1', %w[src1 other]], ['c2', %w[other]]),
             { 'link' => '<https://cm.example.com/api/v2/courses?page=2>; rel="next"' }),
        resp(200, courses(['c3', %w[src1 src2]]))
      ])

      index = CourseTemplateIndex.new(client: client).build(%w[src1 src2])

      assert_equal %w[c1 c3], index['src1']
      assert_equal %w[c3], index['src2']
      assert_equal [[:get, '/api/v2/courses'], [:get, 'https://cm.example.com/api/v2/courses?page=2']],
                   client.calls
    end

    def test_missing_source_yields_empty_list
      client = FakeClient.new(get: [resp(200, courses(['c1', %w[other]]))])
      assert_empty CourseTemplateIndex.new(client: client).build(%w[src1])['src1']
    end

    def test_handles_courses_without_templates_and_without_items
      client = FakeClient.new(get: [resp(200, { 'items' => [{ 'id' => 'c1' }] })])
      assert_empty CourseTemplateIndex.new(client: client).build(%w[src1])['src1']

      client = FakeClient.new(get: [resp(200, {})])
      assert_empty CourseTemplateIndex.new(client: client).build(%w[src1])['src1']
    end

    def test_link_header_without_next_stops
      client = FakeClient.new(get: [resp(200, courses, { 'link' => '<https://x/?page=1>; rel="prev"' })])
      CourseTemplateIndex.new(client: client).build(%w[src1])
      assert_equal 1, client.calls.size
    end

    def test_non_200_raises_api_error
      client = FakeClient.new(get: [resp(500, { 'error' => 'boom' }, { 'x-request-id' => 'r9' })])

      error = assert_raises(ApiError) { CourseTemplateIndex.new(client: client).build(%w[src1]) }

      assert_includes error.message, 'Could not list courses'
      assert_includes error.message, 'HTTP 500'
      assert_includes error.message, 'error=boom'
      assert_includes error.message, 'request_id=r9'
    end
  end

  class VerificationPollerTest < Minitest::Test
    include TestHelpers

    def poller(client, timeout: 60)
      VerificationPoller.new(client: client, poll_interval: 0, poll_timeout: timeout)
    end

    def poll(client, **opts)
      poller(client, **opts).poll(course_id: 'c1', skytap_id: 'dst1')
    end

    def test_303_is_added
      client = FakeClient.new(get: [resp(303)])
      assert_equal :added, poll(client)
      assert_equal [[:get, '/api/v2/courses/c1/template_verifications/dst1']], client.calls
    end

    def test_pending_then_added
      client = FakeClient.new(get: [resp(200, { 'status' => 'pending' }), resp(200, { 'status' => 'pending' }),
                                    resp(303)])
      assert_equal :added, poll(client)
      assert_equal 3, client.calls.size
    end

    def test_failed_with_last_error_raises
      client = FakeClient.new(get: [resp(200, { 'status' => 'failed', 'last_error' => 'no access' },
                                         { 'x-request-id' => 'r2' })])

      error = assert_raises(CourseMigrationError) { poll(client) }

      assert_includes error.message, 'no access'
      assert_includes error.message, 'request_id=r2'
    end

    def test_failed_without_last_error_raises
      client = FakeClient.new(get: [resp(200, { 'status' => 'failed' })])
      error = assert_raises(CourseMigrationError) { poll(client) }
      assert_includes error.message, 'destination verification failed'
    end

    def test_unexpected_status_raises
      client = FakeClient.new(get: [resp(404, { 'error' => 'gone' })])
      error = assert_raises(CourseMigrationError) { poll(client) }
      assert_includes error.message, 'HTTP 404'
    end

    def test_times_out
      client = FakeClient.new(get: [resp(200, { 'status' => 'pending' })])
      assert_equal :timed_out, poll(client, timeout: 0)
    end

    def test_non_hash_200_body_is_treated_as_pending
      client = FakeClient.new(get: [resp(200, '[]')])
      assert_equal :timed_out, poll(client, timeout: 0)
    end
  end

  class TemplateMigratorTest < Minitest::Test
    include TestHelpers

    class FakePoller
      attr_reader :calls

      def initialize(outcome) = (@outcome = outcome; @calls = [])

      def poll(course_id:, skytap_id:)
        @calls << [course_id, skytap_id]
        @outcome
      end
    end

    def migrate(client, poller: FakePoller.new(:added), dry_run: false)
      TemplateMigrator.new(client: client, poller: poller, dry_run: dry_run)
                      .migrate_course(course_id: 'c1', mapping: mapping)
    end

    def already_present_body
      { 'errors' => [{ 'attribute' => 'skytap_id', 'message' => 'Template dst1 is already on this course' }] }
    end

    def test_dry_run_makes_no_calls
      client = FakeClient.new
      result = migrate(client, dry_run: true)

      assert_equal 'success', result.status
      assert_empty client.calls
      assert_includes result.detail, '[dry-run]'
      assert_includes result.detail, 'dst1'
      assert_includes result.detail, 'src1'
    end

    def test_201_then_202_is_migrated
      client = FakeClient.new(post: [resp(201)], delete: [resp(202)])
      result = migrate(client)

      assert_equal 'success', result.status
      assert_equal 'migrated', result.detail
      assert_equal %i[post delete], client.verbs
      assert_equal [:post, '/api/v2/courses/c1/templates', { skytap_id: 'dst1', name: 'Dest One' }],
                   client.calls[0]
      assert_equal [:delete, '/api/v2/courses/c1/templates/src1?replacement_skytap_id=dst1'], client.calls[1]
    end

    def test_result_carries_ids
      client = FakeClient.new(post: [resp(201)], delete: [resp(202)])
      result = migrate(client)

      assert_equal %w[c1 src1 dst1 success migrated], result.to_a
    end

    def test_replacement_id_is_url_encoded
      m = Mapping.new(source_skytap_id: 'src1', destination_skytap_id: 'a b&c', destination_name: 'n')
      client = FakeClient.new(post: [resp(201)], delete: [resp(202)])
      TemplateMigrator.new(client: client, poller: FakePoller.new(:added), dry_run: false)
                      .migrate_course(course_id: 'c1', mapping: m)

      assert_equal '/api/v2/courses/c1/templates/src1?replacement_skytap_id=a+b%26c', client.calls[1][1]
    end

    def test_202_waits_for_verification_then_deletes
      poller = FakePoller.new(:added)
      client = FakeClient.new(post: [resp(202)], delete: [resp(202)])
      result = migrate(client, poller: poller)

      assert_equal 'success', result.status
      assert_equal [%w[c1 dst1]], poller.calls
      assert_equal %i[post delete], client.verbs
    end

    def test_verification_failed_never_deletes
      client = FakeClient.new(post: [resp(202)])
      result = migrate(client, poller: FakePoller.new(:failed))

      assert_equal 'failure', result.status
      assert_includes result.detail, 'verification failed'
      assert_equal %i[post], client.verbs
    end

    def test_verification_timeout_never_deletes
      client = FakeClient.new(post: [resp(202)])
      result = migrate(client, poller: FakePoller.new(:timed_out))

      assert_equal 'failure', result.status
      assert_includes result.detail, 'timed out'
      assert_equal %i[post], client.verbs
    end

    def test_poller_course_migration_error_becomes_failure
      poller = Object.new
      poller.define_singleton_method(:poll) { |**| raise CourseMigrationError, 'poll blew up' }
      client = FakeClient.new(post: [resp(202)])
      result = migrate(client, poller: poller)

      assert_equal 'failure', result.status
      assert_equal 'poll blew up', result.detail
      assert_equal %i[post], client.verbs
    end

    def test_422_already_present_proceeds_to_delete
      client = FakeClient.new(post: [resp(422, already_present_body)], delete: [resp(202)])
      result = migrate(client)

      assert_equal 'success', result.status
      assert_equal %i[post delete], client.verbs
    end

    def test_422_other_reason_fails_without_delete
      body = { 'errors' => [{ 'attribute' => 'skytap_id', 'message' => 'is not a valid template' }] }
      client = FakeClient.new(post: [resp(422, body)])
      result = migrate(client)

      assert_equal 'failure', result.status
      assert_includes result.detail, 'HTTP 422'
      assert_equal %i[post], client.verbs
    end

    def test_422_already_present_message_on_other_attribute_fails
      body = { 'errors' => [{ 'attribute' => 'name', 'message' => 'already on this course' }] }
      client = FakeClient.new(post: [resp(422, body)])

      assert_equal 'failure', migrate(client).status
      assert_equal %i[post], client.verbs
    end

    def test_422_with_unparseable_body_fails
      client = FakeClient.new(post: [resp(422, '<html>')])
      assert_equal 'failure', migrate(client).status
    end

    def test_unexpected_post_status_fails_without_delete
      [400, 401, 403, 404, 423, 429, 500, 503].each do |status|
        client = FakeClient.new(post: [resp(status, { 'error' => 'nope' }, { 'x-request-id' => 'r3' })])
        result = migrate(client)

        assert_equal 'failure', result.status, "status #{status}"
        assert_includes result.detail, "POST failed: HTTP #{status}"
        assert_includes result.detail, 'request_id=r3'
        assert_equal %i[post], client.verbs
      end
    end

    def test_delete_404_means_source_already_removed
      client = FakeClient.new(post: [resp(201)], delete: [resp(404)])
      result = migrate(client)

      assert_equal 'success', result.status
      assert_equal 'source already removed', result.detail
    end

    def test_unexpected_delete_status_fails
      [400, 422, 423, 429, 500, 503].each do |status|
        client = FakeClient.new(post: [resp(201)], delete: [resp(status, { 'errors' => ['bad'] })])
        result = migrate(client)

        assert_equal 'failure', result.status, "status #{status}"
        assert_includes result.detail, "DELETE failed: HTTP #{status}"
      end
    end

    def test_network_error_on_post_becomes_failure
      client = FakeClient.new(post: [NetworkError.new('POST failed: timeout')])
      result = migrate(client)

      assert_equal 'failure', result.status
      assert_includes result.detail, 'timeout'
    end

    def test_network_error_on_delete_becomes_failure
      client = FakeClient.new(post: [resp(201)], delete: [NetworkError.new('conn reset')])
      result = migrate(client)

      assert_equal 'failure', result.status
      assert_equal 'conn reset', result.detail
    end

    def test_migrator_does_not_retry_by_itself
      client = FakeClient.new(post: [resp(429), resp(201)], delete: [resp(202)])
      assert_equal 'failure', migrate(client).status
      assert_equal 1, client.calls.size
    end

    def test_describe_response_mentions_attempts_only_after_retries
      once = resp(423, { 'error' => 'busy' })
      once.attempts = 1
      many = resp(423, { 'error' => 'busy' })
      many.attempts = 5

      assert_equal 'HTTP 423: error=busy', TemplateMigrator.describe_response(once)
      assert_equal 'HTTP 423: error=busy (after 5 attempts)', TemplateMigrator.describe_response(many)
    end

    def test_describe_response_variants
      describe = ->(r) { TemplateMigrator.describe_response(r) }

      assert_equal 'HTTP 500: empty response body', describe.call(resp(500))
      assert_equal 'HTTP 502: body=<html>', describe.call(resp(502, '<html>'))
      assert_equal 'HTTP 400: error=bad; message=worse', describe.call(resp(400, { 'error' => 'bad', 'message' => 'worse' }))
      assert_equal 'HTTP 422: last_error=x; request_id=abc',
                   describe.call(resp(422, { 'last_error' => 'x' }, { 'x-request-id' => 'abc' }))
      assert_includes describe.call(resp(422, { 'errors' => [{ 'a' => 1 }, 'plain'] })), 'plain'
    end

    def test_request_id
      assert_equal 'request_id=r1', TemplateMigrator.request_id(resp(200, nil, { 'x-request-id' => 'r1' }))
      assert_equal 'request_id=unknown', TemplateMigrator.request_id(resp(200))
    end
  end

  class ClientAndMigratorIntegrationTest < Minitest::Test
    include TestHelpers

    def setup
      @original_stderr = $stderr
      $stderr = StringIO.new
    end

    def teardown
      $stderr = @original_stderr
    end

    def test_rate_limited_calls_recover_end_to_end
      sleeps = []
      client = build_client(sleeper: ->(s) { sleeps << s })
      migrator = TemplateMigrator.new(client: client, poller: nil, dry_run: false)

      script = [http_resp(429), http_resp(201), http_resp(423, '', { 'retry-after' => '30' }),
                http_resp(423), http_resp(202)]
      stub_http(script) do |requests|
        result = migrator.migrate_course(course_id: 'c1', mapping: mapping)

        assert_equal 'success', result.status
        assert_equal 'migrated', result.detail
        assert_equal %w[POST POST DELETE DELETE DELETE], requests.map { |r| r[:req].method }
      end
      assert_equal [1.0, 30, 2.0], sleeps
    end

    def test_exhausted_post_retries_fail_without_delete
      client = build_client(sleeper: ->(_) {})
      migrator = TemplateMigrator.new(client: client, poller: nil, dry_run: false)

      stub_http(Array.new(10) { http_resp(429) }) do |requests|
        result = migrator.migrate_course(course_id: 'c1', mapping: mapping)

        assert_equal 'failure', result.status
        assert_includes result.detail, 'POST failed: HTTP 429'
        assert_includes result.detail, '(after 5 attempts)'
        assert_equal ['POST'] * ApiClient::MAX_ATTEMPTS, requests.map { |r| r[:req].method }
      end
    end
  end

  class InputReaderTest < Minitest::Test
    def with_csv(content)
      Tempfile.create(['map', '.csv']) do |f|
        f.write(content)
        f.flush
        yield f.path
      end
    end

    def test_reads_and_strips_rows
      with_csv("source_skytap_id,destination_skytap_id,destination_name\n s1 , d1 , Name One \ns2,d2,Two\n") do |path|
        mappings = InputReader.read(path)

        assert_equal 2, mappings.size
        assert_equal Mapping.new(source_skytap_id: 's1', destination_skytap_id: 'd1', destination_name: 'Name One'),
                     mappings.first
      end
    end

    def test_missing_file
      error = assert_raises(InputError) { InputReader.read('/nonexistent/file.csv') }
      assert_includes error.message, 'no such file'
    end

    def test_missing_columns
      with_csv("source_skytap_id,destination_skytap_id\ns1,d1\n") do |path|
        error = assert_raises(InputError) { InputReader.read(path) }
        assert_includes error.message, 'destination_name'
      end
    end

    def test_blank_value_reports_row_number
      with_csv("source_skytap_id,destination_skytap_id,destination_name\ns1,d1,N\ns2, ,N\n") do |path|
        error = assert_raises(InputError) { InputReader.read(path) }
        assert_includes error.message, 'row 3'
        assert_includes error.message, 'destination_skytap_id is blank'
      end
    end

    def test_header_only_file_yields_no_mappings
      with_csv("source_skytap_id,destination_skytap_id,destination_name\n") do |path|
        assert_empty InputReader.read(path)
      end
    end
  end

  class OptionsAndConfigTest < Minitest::Test
    def test_defaults
      options = RegionMigration.parse_options(%w[--csv a.csv])

      assert_equal 'a.csv', options.input_csv
      assert_equal false, options.dry_run
      assert_equal 5, options.poll_interval
      assert_equal 120, options.poll_timeout
    end

    def test_all_flags
      options = RegionMigration.parse_options(%w[--csv a.csv --dry-run --poll-interval 2 --poll-timeout 9])

      assert_equal true, options.dry_run
      assert_equal 2, options.poll_interval
      assert_equal 9, options.poll_timeout
    end

    def test_csv_required
      assert_raises(InputError) { RegionMigration.parse_options([]) }
    end

    def test_invalid_option
      assert_raises(OptionParser::ParseError) { RegionMigration.parse_options(%w[--csv a.csv --bogus]) }
      assert_raises(OptionParser::ParseError) { RegionMigration.parse_options(%w[--csv a.csv --poll-interval x]) }
    end

    def test_help_exits_zero
      out, = capture_io do
        error = assert_raises(SystemExit) { RegionMigration.parse_options(%w[--help]) }
        assert_equal 0, error.status
      end
      assert_includes out, '--csv'
    end

    def with_env(vars)
      keys = %w[COURSE_MANAGER_URL COURSE_MANAGER_TOKEN COURSE_MANAGER_SECRET]
      saved = keys.to_h { |k| [k, ENV[k]] }
      keys.each { |k| ENV.delete(k) }
      vars.each { |k, v| ENV[k] = v }
      yield
    ensure
      saved.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    end

    def test_config_from_env
      with_env('COURSE_MANAGER_URL' => 'https://x', 'COURSE_MANAGER_TOKEN' => 't',
               'COURSE_MANAGER_SECRET' => 's') do
        assert_equal %w[https://x t s], RegionMigration.config_from_env
      end
    end

    def test_config_requires_url
      with_env('COURSE_MANAGER_TOKEN' => 't', 'COURSE_MANAGER_SECRET' => 's') do
        assert_raises(InputError) { RegionMigration.config_from_env }
      end
    end

    def test_config_requires_credentials
      with_env('COURSE_MANAGER_URL' => 'https://x', 'COURSE_MANAGER_TOKEN' => 't') do
        assert_raises(InputError) { RegionMigration.config_from_env }
      end
      with_env('COURSE_MANAGER_URL' => 'https://x', 'COURSE_MANAGER_SECRET' => 's') do
        assert_raises(InputError) { RegionMigration.config_from_env }
      end
    end
  end

  class RunTest < Minitest::Test
    include TestHelpers

    ENV_VARS = { 'COURSE_MANAGER_URL' => 'https://cm.example.com', 'COURSE_MANAGER_TOKEN' => 't',
                 'COURSE_MANAGER_SECRET' => 's' }.freeze

    def run_script(csv, client, extra_args = [])
      saved = ENV_VARS.keys.to_h { |k| [k, ENV[k]] }
      ENV_VARS.each { |k, v| ENV[k] = v }
      status = nil
      out, err = capture_io do
        status = assert_raises(SystemExit) do
          Tempfile.create(['map', '.csv']) do |f|
            f.write(csv)
            f.flush
            RegionMigration.run(['--csv', f.path, '--poll-interval', '0', *extra_args], client: client)
          end
        end.status
      end
      [status, out, err]
    ensure
      saved.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    end

    CSV_TEXT = "source_skytap_id,destination_skytap_id,destination_name\nsrc1,dst1,Dest One\nsrc9,dst9,Nine\n".freeze

    def courses_page
      resp(200, { 'items' => [{ 'id' => 'c1', 'skytap_templates' => [{ 'skytap_id' => 'src1' }] },
                              { 'id' => 'c2', 'skytap_templates' => [{ 'skytap_id' => 'src1' }] }] })
    end

    def test_full_run_succeeds_and_skips_unused_sources
      client = FakeClient.new(get: [courses_page], post: [resp(201), resp(201)], delete: [resp(202), resp(202)])

      status, out, err = run_script(CSV_TEXT, client)

      assert_equal 0, status
      assert_includes out, 'Done: 2 course(s) processed, 0 failure(s).'
      assert_includes out, 'course c1 src1->dst1: success (migrated)'
      assert_includes err, 'No live course has source template src9'
      assert_equal %i[get post delete post delete], client.verbs
    end

    def test_run_exits_nonzero_on_failure
      client = FakeClient.new(get: [courses_page], post: [resp(201), resp(400)], delete: [resp(202)])

      status, out, = run_script(CSV_TEXT, client)

      assert_equal 1, status
      assert_includes out, '1 failure(s)'
    end

    def test_dry_run_makes_only_the_scan_call
      client = FakeClient.new(get: [courses_page])

      status, out, = run_script(CSV_TEXT, client, ['--dry-run'])

      assert_equal 0, status
      assert_equal %i[get], client.verbs
      assert_includes out, '[dry-run]'
    end
  end
end
