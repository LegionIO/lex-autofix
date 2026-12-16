# frozen_string_literal: true

require_relative 'triage'
require_relative 'diagnose'
require_relative 'fix'
require_relative 'ship'
require_relative '../helpers/privacy'
require_relative '../helpers/batch_buffer'

module Legion
  module Extensions
    module Autofix
      module Runners
        module Pipeline
          include Legion::Extensions::Helpers::Lex if defined?(Legion::Extensions::Helpers::Lex)
          include Triage
          include Diagnose
          include Fix
          include Ship
          include Legion::Extensions::Autofix::Helpers::Privacy

          def self.buffer
            @buffer ||= begin
              window   = Legion::Settings.dig(:autofix, :batch, :window_seconds)  rescue nil # rubocop:disable Style/RescueModifier
              count    = Legion::Settings.dig(:autofix, :batch, :count_threshold) rescue nil # rubocop:disable Style/RescueModifier
              opts = {}
              opts[:window_seconds]  = window if window
              opts[:count_threshold] = count  if count
              Helpers::BatchBuffer.new(**opts)
            end
          end

          def handle_log_event(**event)
            return { success: false, reason: 'autofix is disabled' } unless autofix_enabled?

            fingerprint = event[:error_fingerprint]
            if fingerprint
              return { success: true, action: :skip_wip } unless cache_get("autofix:wip:#{fingerprint}").nil?
              return { success: true, action: :skip_fixed } unless cache_get("autofix:fixed:#{fingerprint}").nil?
            end

            Pipeline.buffer.add(event)
            run_pipeline if Pipeline.buffer.flush_ready?
            { success: true }
          end

          def run_pipeline
            return { success: false, reason: 'autofix is disabled' } unless autofix_enabled?

            events = Pipeline.buffer.flush!
            triage_result = batch_triage(events: events)
            return triage_result unless triage_result[:success]

            triage_result[:actionable].each do |cluster|
              autofix_cluster_events!(cluster: cluster, events: events)
              cluster_result = process_cluster(cluster: cluster, events: events)
              return cluster_result unless cluster_result[:success]
            end

            { success: true }
          rescue StandardError => e
            autofix_failure(error: e)
          end

          def process_cluster(cluster:, events:)
            selected_events = autofix_cluster_events!(cluster: cluster, events: events)
            org = Legion::Settings.dig(:autofix, :github, :org)
            repo = cluster[:suggested_repo]
            autofix_destination!(owner: org, repo: repo)
            token        = resolve_token
            max_retries  = resolve_max_retries
            checkout_dir = resolve_checkout_dir

            github_result = check_github(cluster: cluster, events: events, token: token, org: org)
            return github_result unless github_result[:success]

            issue_number = github_result[:issue_number]
            return { success: true, action: :issue_only } if github_result[:action] == :skipped

            summary  = cluster[:summary].to_s
            repo_url = "https://github.com/#{org}/#{repo}.git"
            branch   = autofix_generated_branch(owner: org, repo: repo, issue_number: issue_number)

            fix_result = attempt_fix(
              repo_url:      repo_url,
              branch:        branch,
              error_details: selected_events.first,
              max_retries:   max_retries,
              checkout_dir:  checkout_dir,
              org:           org,
              repo:          repo
            )

            return fix_result unless fix_result[:success]

            ship(
              checkout_path: fix_result[:checkout_path],
              owner:         org,
              repo:          repo,
              branch:        branch,
              issue_number:  issue_number,
              summary:       summary,
              token:         token,
              checkout_dir:  checkout_dir
            )
          rescue StandardError => e
            autofix_failure(error: e)
          end

          private

          def resolve_token
            Legion::Settings.dig(:autofix, :github, :token)
          rescue StandardError => e
            autofix_log(error: e, context: 'autofix token unavailable')
            nil
          end

          def resolve_org
            Legion::Settings.dig(:autofix, :github, :org)
          rescue StandardError => e
            autofix_log(error: e, context: 'autofix organization unavailable')
            nil
          end

          def resolve_max_retries
            Legion::Settings.dig(:autofix, :llm, :max_retries) || 3
          rescue StandardError => e
            autofix_log(error: e, context: 'autofix retries unavailable')
            3
          end

          def resolve_checkout_dir
            Legion::Settings.dig(:autofix, :checkout_dir)
          rescue StandardError => e
            autofix_log(error: e, context: 'autofix checkout directory unavailable')
            nil
          end

          def slug(text)
            text.to_s.downcase.gsub(/[^a-z0-9]+/, '-').slice(0, 40).chomp('-')
          end

          def cache_get(key)
            return unless defined?(Legion::Cache)

            cache = Legion::Cache
            cache.get(key)
          end

          def cache_set(key, value, ttl: 60)
            return unless defined?(Legion::Cache)

            cache = Legion::Cache
            cache.set(key, value, ttl)
          end
        end
      end
    end
  end
end
