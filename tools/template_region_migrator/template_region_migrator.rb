#!/usr/bin/env ruby
# Copyright 2026 Kyndryl Inc.

# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at

#     http://www.apache.org/licenses/LICENSE-2.0

# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# frozen_string_literal: true

# Migrates Skytap templates to a new region across every Course Manager course that uses them, by
# driving Course Manager's v2 API (POST .../templates, then DELETE .../templates/{id} with a
# replacement). See examples/region_migration/README.md for the input CSV format, required
# environment variables, and how to rerun against failures. Results are printed to stdout.
#
# This tool intentionally depends on nothing but the Ruby standard library (net/http, json, csv,
# optparse), to match the bar set by the rest of this repository's examples/.
#
# Why this exists: Course Manager's v2 API gives a migration every building block it needs (adding a
# template, polling a background verification, removing a template while safely re-pointing its
# unprovisioned participants at a replacement) but deliberately does not supply the source->destination
# mapping or walk it across courses -- that is the caller's job. See course_manager's
# doc/api_v2_course_templates.md, §5.7.
#
# Safety properties this script maintains (do not weaken these when adapting it):
# - The source is never removed (DELETE) unless the destination add is first confirmed present (201,
#   a verification resolving to 303, or a 422 saying it is already on the course). A course where the
#   add fails or never resolves is recorded as a failure and is not touched by DELETE.
# - Every course is handled independently: one course's failure is logged and the run continues.
# - --dry-run performs no POST or DELETE; it only prints what would happen.
# - A rerun over the same input CSV is safe: "destination already present" (422) and "source already
#   removed" (404) are both treated as success, not errors.

require 'csv'
require 'json'
require 'net/http'
require 'openssl'
require 'optparse'
require 'set'
require 'timeout'
require 'uri'

module RegionMigration
  INPUT_CSV_HEADERS = %w[source_skytap_id destination_skytap_id destination_name].freeze
  # One row of the input CSV: a single source->destination template replacement to apply everywhere
  # the source template is still live on a course.
  Mapping = Struct.new(:source_skytap_id, :destination_skytap_id, :destination_name, keyword_init: true)

  Result = Struct.new(:course_id, :source_skytap_id, :destination_skytap_id, :status, :detail, keyword_init: true) do
    def self.success(course_id:, mapping:, detail:)
      new(course_id: course_id, source_skytap_id: mapping.source_skytap_id,
          destination_skytap_id: mapping.destination_skytap_id, status: 'success', detail: detail)
    end

    def self.failure(course_id:, mapping:, detail:)
      new(course_id: course_id, source_skytap_id: mapping.source_skytap_id,
          destination_skytap_id: mapping.destination_skytap_id, status: 'failure', detail: detail)
    end

    def to_a
      [course_id, source_skytap_id, destination_skytap_id, status, detail]
    end
  end

  class InputError < StandardError; end

  # Raised when the course scan fails or the API cannot be reached; there is nothing to migrate
  # without the scan, so this aborts the run with a clean message.
  class ApiError < StandardError; end

  # Raised by ApiClient for transport-level failures (timeouts, refused connections, TLS, DNS).
  class NetworkError < ApiError; end

  # Raised to abandon a single course partway through -- caught by TemplateMigrator and turned into a
  # failure Result. Never raised after the destination add is confirmed and before the delete begins;
  # see TemplateMigrator#migrate_course.
  class CourseMigrationError < StandardError; end

  # Thin wrapper over Net::HTTP: Basic Auth, JSON request/response bodies, and following the `Link:
  # rel="next"` pagination header. Opens a fresh connection per request rather than keeping one alive
  # -- simpler, and the request volume here (one paginated course scan, plus two calls per affected
  # course) does not warrant the complexity of connection reuse. Also retries 423/429 responses with
  # backoff (see RETRYABLE_STATUSES); network errors and everything else are surfaced to the caller.
  class ApiClient
    Response = Struct.new(:status, :body, :headers, :method, :uri, :attempts) do
      # Written as a regular method, not an endless one: `def json = x if y` parses the trailing
      # `if` as guarding the whole definition (evaluated once, at class-body time, against whatever
      # `y` resolves to there) rather than the returned expression, which is not what it looks like.
      def json
        JSON.parse(body) if body && !body.empty?
      rescue JSON::ParserError
        nil
      end
    end

    # Only statuses the API uses to say "try again shortly" are retried: 429 (rate limited) and 423
    # (resource busy, e.g. a concurrent change to the course's templates). Either may carry a numeric
    # Retry-After. 5xx is deliberately not retried: it signals an unexpected server fault, which should
    # surface as a failure with its request id; reruns are safe.
    RETRYABLE_STATUSES = [423, 429].freeze
    MAX_ATTEMPTS = 5
    BASE_BACKOFF = 1.0
    MAX_BACKOFF = 60.0
    MIN_BACKOFF = 1.0

    # @param sleeper [#call] Called with the number of seconds to wait between retries.
    # @param transport [#start] Anything with Net::HTTP's `start(host, port, use_ssl:)` interface.
    # Both are injectable so tests need neither real waits nor real sockets.
    def initialize(base_url:, token:, secret:, sleeper: ->(seconds) { sleep(seconds) }, transport: Net::HTTP)
      @base_uri = URI.parse(base_url)
      @token = token
      @secret = secret
      @sleeper = sleeper
      @transport = transport
    end

    # @param path_or_url [String] An absolute URL (as given in a Link header) or a path relative to
    #   base_url.
    def get(path_or_url) = request(Net::HTTP::Get, path_or_url)

    def post(path, json_body) = request(Net::HTTP::Post, path, json_body)

    def delete(path) = request(Net::HTTP::Delete, path)

    private

    # Retries 423/429 with exponential backoff, honoring a numeric Retry-After header. Both statuses mean
    # "not now" rather than "failed": 429 is rejected before the request is processed, and 423 reports a
    # busy resource. Even if a retried request had taken effect, the callers treat the repeat outcomes
    # (422 "already on this course" for POST, 404 for DELETE) as success. After the last attempt the final
    # response is returned for the caller to handle.
    def request(http_class, path_or_url, json_body = nil)
      attempt = 1
      loop do
        response = perform(http_class, path_or_url, json_body)
        response.attempts = attempt
        return response unless RETRYABLE_STATUSES.include?(response.status) && attempt < MAX_ATTEMPTS

        delay = retry_delay(response, attempt)
        warn "#{response.method} #{response.uri.request_uri} returned HTTP #{response.status}; " \
             "retrying in #{delay}s (attempt #{attempt} of #{MAX_ATTEMPTS})"
        @sleeper.call(delay)
        attempt += 1
      end
    end

    def retry_delay(response, attempt)
      retry_after = response.headers['retry-after'].to_s
      delay = retry_after.match?(/\A\d+\z/) ? retry_after.to_i : BASE_BACKOFF * (2**(attempt - 1))
      delay.clamp(MIN_BACKOFF, MAX_BACKOFF)
    end

    def perform(http_class, path_or_url, json_body)
      uri = absolute_uri(path_or_url)
      req = http_class.new(uri)
      req.basic_auth(@token, @secret)
      if json_body
        req['Content-Type'] = 'application/json'
        req.body = json_body.to_json
      end

      http_response = begin
        @transport.start(uri.host, uri.port, use_ssl: uri.scheme == 'https') do |http|
          http.request(req)
        end
      rescue SocketError, SystemCallError, IOError, Timeout::Error, OpenSSL::SSL::SSLError => e
        raise NetworkError, "#{http_class::METHOD} #{uri} failed: #{e.class}: #{e.message}"
      end

      Response.new(http_response.code.to_i, http_response.body, http_response.each_header.to_h,
                   http_class::METHOD, uri)
    end

    def absolute_uri(path_or_url)
      path_or_url.start_with?('http://', 'https://') ? URI.parse(path_or_url) : (@base_uri + path_or_url)
    end
  end

  # Builds, in one paginated pass over GET /api/v2/courses, a map of source_skytap_id -> course ids
  # with a live template matching it. There is no "courses with template X" query endpoint, so this
  # is the one full scan the API's design anticipates; doing it once for every row in the input CSV,
  # rather than once per row, is why this is a class of its own instead of being inlined.
  class CourseTemplateIndex
    def initialize(client:)
      @client = client
    end

    # @param source_skytap_ids [Array<String>]
    # @return [Hash{String => Array<String>}] source_skytap_id => course ids
    def build(source_skytap_ids)
      wanted = source_skytap_ids.to_set
      index = Hash.new { |h, k| h[k] = [] }

      each_course do |course|
        course_id = course['id']
        Array(course['skytap_templates']).each do |template|
          skytap_id = template['skytap_id']
          index[skytap_id] << course_id if wanted.include?(skytap_id)
        end
      end

      index
    end

    private

    def each_course
      url = '/api/v2/courses'
      loop do
        response = @client.get(url)
        unless response.status == 200
          raise ApiError, "Could not list courses: GET #{url} failed: " \
                          "#{TemplateMigrator.describe_response(response)}"
        end

        Array(response.json['items']).each { |course| yield course }

        url = next_link(response.headers)
        break unless url
      end
    end

    def next_link(headers)
      link_header = headers['link']
      return nil unless link_header

      match = link_header.match(/<([^>]+)>;\s*rel="next"/)
      match && match[1]
    end
  end

  # Polls a pending template-add's verification resource until it reaches a terminal state: the
  # template now exists (303), the background job failed, or the timeout elapses. Backs off between
  # polls instead of hammering the API -- VerifyAndAddSkytapTemplateJob runs in the background, not
  # synchronously.
  class VerificationPoller
    TERMINAL_STATUSES = %w[failed].freeze

    def initialize(client:, poll_interval:, poll_timeout:)
      @client = client
      @poll_interval = poll_interval
      @poll_timeout = poll_timeout
    end

    # @return [Symbol] :added, :failed, or :timed_out
    def poll(course_id:, skytap_id:)
      deadline = Time.now + @poll_timeout
      path = "/api/v2/courses/#{course_id}/template_verifications/#{skytap_id}"

      loop do
        response = @client.get(path)

        case response.status
        when 303 then return :added
        when 200
          body = response.json
          if TERMINAL_STATUSES.include?(body.is_a?(Hash) && body['status'])
            if body['last_error']
              raise CourseMigrationError, "destination verification failed: #{body['last_error']} " \
                                          "[GET #{path}, #{TemplateMigrator.request_id(response)}]"
            end

            raise CourseMigrationError, "destination verification failed: " \
                                        "#{TemplateMigrator.describe_response(response)} [GET #{path}]"
          end
        else
          raise CourseMigrationError, "destination verification failed: " \
                                      "#{TemplateMigrator.describe_response(response)} [GET #{path}]"
        end

        return :timed_out if Time.now >= deadline

        sleep @poll_interval
      end
    end
  end

  # Applies one Mapping to every course a CourseTemplateIndex says has a live source template,
  # recording one Result per course. Encapsulates the one safety rule that matters most: step 2
  # (DELETE the source) only ever runs after step 1 (POST the destination) is confirmed.
  class TemplateMigrator
    ALREADY_PRESENT_ATTRIBUTE = 'skytap_id'
    ALREADY_PRESENT_MESSAGE = 'already on this course'

    def initialize(client:, poller:, dry_run:)
      @client = client
      @poller = poller
      @dry_run = dry_run
    end

    # @return [Result]
    def migrate_course(course_id:, mapping:)
      if @dry_run
        detail = "would POST destination #{mapping.destination_skytap_id}, then DELETE source " \
                 "#{mapping.source_skytap_id} replacement_skytap_id=#{mapping.destination_skytap_id}"
        return Result.success(course_id: course_id, mapping: mapping, detail: "[dry-run] #{detail}")
      end

      add_destination(course_id: course_id, mapping: mapping)
      remove_source(course_id: course_id, mapping: mapping)
    rescue CourseMigrationError, NetworkError => e
      Result.failure(course_id: course_id, mapping: mapping, detail: e.message)
    end

    private

    # @raise [CourseMigrationError] if the destination cannot be confirmed present. Never reaches
    #   remove_source in that case -- the one invariant this whole script exists to protect.
    def add_destination(course_id:, mapping:)
      response = @client.post(
        "/api/v2/courses/#{course_id}/templates",
        { skytap_id: mapping.destination_skytap_id, name: mapping.destination_name }
      )

      case response.status
      when 201 then nil # destination now exists; proceed to remove_source
      when 202 then await_verification(course_id: course_id, mapping: mapping)
      when 422
        raise CourseMigrationError, self.class.describe_response(response) unless already_present?(response)
      else
        raise CourseMigrationError, "POST failed: #{self.class.describe_response(response)}"
      end
    end

    def await_verification(course_id:, mapping:)
      case @poller.poll(course_id: course_id, skytap_id: mapping.destination_skytap_id)
      when :added then nil
      when :failed then raise CourseMigrationError, 'destination verification failed'
      when :timed_out then raise CourseMigrationError, 'destination verification timed out'
      end
    end

    def already_present?(response)
      body = response.json
      errors = body.is_a?(Hash) ? Array(body['errors']) : []
      errors.any? do |error|
        error.is_a?(Hash) && error['attribute'] == ALREADY_PRESENT_ATTRIBUTE &&
          error['message'].to_s.include?(ALREADY_PRESENT_MESSAGE)
      end
    end

    def remove_source(course_id:, mapping:)
      path = "/api/v2/courses/#{course_id}/templates/#{mapping.source_skytap_id}" \
             "?replacement_skytap_id=#{URI.encode_www_form_component(mapping.destination_skytap_id)}"
      response = @client.delete(path)

      case response.status
      when 202 then Result.success(course_id: course_id, mapping: mapping, detail: 'migrated')
      when 404 then Result.success(course_id: course_id, mapping: mapping, detail: 'source already removed')
      else
        raise CourseMigrationError, "DELETE failed: #{self.class.describe_response(response)}"
      end
    end

    def self.request_id(response)
      "request_id=#{response.headers['x-request-id'] || 'unknown'}"
    end

    def self.describe_response(response)
      parsed_body = response.json
      details = []

      if parsed_body.is_a?(Hash)
        %w[last_error error message].each do |key|
          details << "#{key}=#{parsed_body[key]}" if parsed_body[key]
        end
        details.concat(Array(parsed_body['errors']).map do |error|
          error.is_a?(Hash) ? error.inspect : error.to_s
        end)
      end

      details << "body=#{response.body}" if details.empty? && !response.body.to_s.empty?
      details << 'empty response body' if details.empty?
      details << "request_id=#{response.headers['x-request-id']}" if response.headers['x-request-id']

      attempts = response.attempts.to_i > 1 ? " (after #{response.attempts} attempts)" : ''
      "HTTP #{response.status}: #{details.join('; ')}#{attempts}"
    end
  end

  class InputReader
    # @return [Array<Mapping>]
    def self.read(path)
      raise InputError, "#{path}: no such file" unless File.exist?(path)

      rows = CSV.read(path, headers: true)
      missing = INPUT_CSV_HEADERS - rows.headers.to_a
      raise InputError, "#{path} is missing column(s): #{missing.join(', ')}" if missing.any?

      rows.each_with_index.map do |row, i|
        INPUT_CSV_HEADERS.each do |column|
          raise InputError, "#{path} row #{i + 2}: #{column} is blank" if row[column].to_s.strip.empty?
        end

        Mapping.new(
          source_skytap_id: row['source_skytap_id'].strip,
          destination_skytap_id: row['destination_skytap_id'].strip,
          destination_name: row['destination_name'].strip
        )
      end
    end
  end

  Options = Struct.new(:input_csv, :dry_run, :poll_interval, :poll_timeout, keyword_init: true)

  def self.parse_options(argv)
    options = Options.new(dry_run: false, poll_interval: 5, poll_timeout: 120)

    OptionParser.new do |parser|
      parser.banner = "Usage: #{File.basename($PROGRAM_NAME)} --csv MAPPING.csv [options]"

      parser.on('--csv PATH', 'Input CSV: source_skytap_id,destination_skytap_id,destination_name') do |v|
        options.input_csv = v
      end
      parser.on('--dry-run', 'Print planned actions; make no POST or DELETE calls') { options.dry_run = true }
      parser.on('--poll-interval SECONDS', Integer, 'Delay between verification polls (default 5)') do |v|
        options.poll_interval = v
      end
      parser.on('--poll-timeout SECONDS', Integer, 'Give up on a pending verification after this long (default 120)') do |v|
        options.poll_timeout = v
      end
      parser.on('-h', '--help', 'Show this help') do
        puts parser
        exit 0
      end
    end.parse!(argv)

    raise InputError, '--csv is required' unless options.input_csv

    options
  end

  # The base URL and credentials are read from the environment only -- credentials must never be a
  # CLI argument (which would end up in shell history and process listings).
  def self.config_from_env
    base_url = ENV['COURSE_MANAGER_URL']
    raise InputError, 'Set COURSE_MANAGER_URL (e.g. https://your-tenant.skytap-portal.com)' if base_url.to_s.empty?

    token = ENV['COURSE_MANAGER_TOKEN']
    secret = ENV['COURSE_MANAGER_SECRET']
    unless token && secret
      raise InputError, 'Set COURSE_MANAGER_TOKEN and COURSE_MANAGER_SECRET in the environment'
    end

    [base_url, token, secret]
  end

  # @param client [ApiClient, nil] Overrides the client built from the environment (for tests).
  def self.run(argv, client: nil)
    options = parse_options(argv)
    mappings = InputReader.read(options.input_csv)
    base_url, token, secret = config_from_env

    client ||= ApiClient.new(base_url: base_url, token: token, secret: secret)
    poller = VerificationPoller.new(client: client, poll_interval: options.poll_interval,
                                    poll_timeout: options.poll_timeout)
    migrator = TemplateMigrator.new(client: client, poller: poller, dry_run: options.dry_run)

    puts "Scanning courses for #{mappings.size} source template(s)..."
    index = CourseTemplateIndex.new(client: client).build(mappings.map(&:source_skytap_id))

    results = mappings.flat_map do |mapping|
      course_ids = index[mapping.source_skytap_id]
      if course_ids.empty?
        warn "No live course has source template #{mapping.source_skytap_id}; skipping."
        next []
      end

      course_ids.map do |course_id|
        result = migrator.migrate_course(course_id: course_id, mapping: mapping)
        puts "course #{course_id} #{mapping.source_skytap_id}->#{mapping.destination_skytap_id}: " \
             "#{result.status} (#{result.detail})"
        result
      end
    end

    failures = results.count { |r| r.status == 'failure' }
    puts "\nDone: #{results.size} course(s) processed, #{failures} failure(s)."
    exit(failures.positive? ? 1 : 0)
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    RegionMigration.run(ARGV)
  rescue RegionMigration::InputError, RegionMigration::ApiError, OptionParser::ParseError => e
    warn "Error: #{e.message}"
    exit 1
  end
end
