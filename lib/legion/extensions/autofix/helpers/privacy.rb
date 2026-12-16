# frozen_string_literal: true

require 'digest'
require 'legion/logging/helper'
require 'shellwords'
module Legion
  module Extensions
    module Autofix
      module Helpers
        module Privacy
          class Blocked < StandardError; end

          module_function

          def autofix_log(error:, context:)
            logger = if respond_to?(:handle_exception, true)
                       self
                     else
                       Object.new.extend(Legion::Logging::Helper)
                     end
            safe_error = StandardError.new("autofix operation failed (#{error.class})")
            safe_error.set_backtrace(["autofix: #{context}"])
            logger.handle_exception(safe_error, handled: true, payload_summary: { operation: context.to_s })
          end

          def autofix_enabled?
            defined?(Legion::Settings) && Legion::Settings.dig(:autofix, :enabled) == true
          rescue StandardError => e
            autofix_log(error: e, context: 'autofix settings unavailable')
            false
          end

          def autofix_authorize!(owner: nil, repo: nil)
            raise Blocked, 'autofix is disabled' unless autofix_enabled?

            configured_org = Legion::Settings.dig(:autofix, :github, :org)
            allowed = Legion::Settings.dig(:autofix, :github, :repositories)
            unless configured_org.is_a?(String) && configured_org.match?(/\A[A-Za-z0-9][A-Za-z0-9-]*\z/) &&
                   allowed.is_a?(Array) && !allowed.empty? &&
                   allowed.all? { |name| name.is_a?(String) && name.match?(/\A[A-Za-z0-9][A-Za-z0-9_.-]*\z/) }
              raise Blocked, 'autofix requires an explicit organization and repository allowlist'
            end
            raise Blocked, 'autofix destination denied' if (owner && owner != configured_org) || (repo && !allowed.include?(repo))

            configured_org
          end

          def autofix_destination!(owner:, repo:)
            raise Blocked, 'autofix destination missing' unless owner.is_a?(String) && repo.is_a?(String)

            autofix_authorize!(owner: owner, repo: repo)
          end

          def autofix_events!(events:)
            autofix_authorize!
            raise Blocked, 'invalid autofix events' unless events.is_a?(Array) && !events.empty?

            events.each do |event|
              raise Blocked, 'event repository missing' unless event.is_a?(Hash) && event[:lex].is_a?(String)

              autofix_authorize!(repo: event[:lex])
            end
          end

          # Indices always refer to the complete events argument, never a prefiltered subset.
          def autofix_cluster_events!(cluster:, events:) # rubocop:disable Metrics/CyclomaticComplexity
            autofix_events!(events: events)
            raise Blocked, 'invalid triage cluster' unless cluster.is_a?(Hash)

            indices = cluster[:events]
            unless cluster[:id].is_a?(String) && cluster[:summary].is_a?(String) &&
                   [true, false].include?(cluster[:actionable]) && indices.is_a?(Array) && !indices.empty? &&
                   indices.uniq == indices && indices.all? { |index| index.is_a?(Integer) && index >= 0 && index < events.length }
              raise Blocked, 'invalid triage event indices or schema'
            end

            selected = indices.map { |index| events.fetch(index) }
            return selected unless cluster[:actionable]

            repo = cluster[:suggested_repo]
            raise Blocked, 'triage repository mismatch' unless repo.is_a?(String) && selected.all? { |event| event[:lex] == repo }

            autofix_authorize!(repo: repo)
            selected
          end

          def autofix_sanitize(value:) # rubocop:disable Metrics/CyclomaticComplexity
            case value
            when Hash
              value.to_h { |key, item| [autofix_sanitize(value: key), autofix_sanitize(value: item)] }
            when Array
              value.map { |item| autofix_sanitize(value: item) }
            when Symbol
              cleaned = autofix_sanitize(value: value.to_s)
              cleaned == value.to_s ? value : cleaned
            when String
              require 'legion/extensions/privatecore/helpers/patterns'
              require 'legion/extensions/privatecore/helpers/redactor'
              patterns = Legion::Extensions::Privatecore::Helpers::Patterns
              detections = patterns.detect(value, enabled: patterns.const_get(:PATTERNS, false).keys, validation: {})
              # Redactor expects disjoint ranges; merge overlapping detectors before replacement.
              ranges = detections.sort_by { |detection| detection[:start] }.each_with_object([]) do |detection, merged|
                if !merged.empty? && detection[:start] < merged.last[:end]
                  merged.last[:end] = [merged.last[:end], detection[:end]].max
                else
                  merged << detection.dup
                end
              end
              result = Legion::Extensions::Privatecore::Helpers::Redactor.redact(value, detections: ranges, mode: :redact)
              cleaned = result.fetch(:cleaned)
              raise Blocked, 'invalid sanitizer result' unless cleaned.is_a?(String)
              raise Blocked, 'sanitizer left detected data' unless patterns.detect(cleaned,
                                                                                   enabled:    patterns.const_get(:PATTERNS, false).keys,
                                                                                   validation: {}).empty?

              cleaned
            when Numeric, TrueClass, FalseClass, NilClass
              value
            else
              raise Blocked, 'unsupported autofix payload'
            end
          rescue LoadError, StandardError => e
            autofix_log(error: e, context: 'autofix sanitization failed')
            raise Blocked, 'autofix privacy sanitization failed', cause: nil
          end

          def autofix_failure(error:)
            { success: false, reason: autofix_sanitize(value: error.message) }
          rescue Blocked => e
            autofix_log(error: e, context: 'autofix failure details withheld')
            { success: false, reason: 'autofix privacy sanitization failed' }
          end

          def autofix_branch!(branch:, owner:, repo:)
            autofix_destination!(owner: owner, repo: repo)
            raise Blocked, 'invalid autofix branch' unless branch.is_a?(String) &&
                                                           branch.match?(%r{\A[A-Za-z0-9][A-Za-z0-9._/-]{0,199}\z}) &&
                                                           !branch.include?('..') && !branch.include?('//') &&
                                                           !branch.include?('/.') && !branch.end_with?('.lock')
            raise Blocked, 'autofix branch contains private data' unless autofix_sanitize(value: branch) == branch

            branch
          end

          def autofix_generated_branch(owner:, repo:, issue_number:)
            autofix_destination!(owner: owner, repo: repo)
            digest = Digest::SHA256.hexdigest("#{owner}/#{repo}/#{issue_number}")[0, 16]
            "autofix/#{issue_number}-#{digest}"
          end

          def autofix_edits!(edits:)
            safe_edits = autofix_sanitize(value: edits)
            raise Blocked, 'autofix edits contain private data' unless safe_edits == edits

            edits
          end

          def autofix_checkout_destination!(checkout_path:, owner: nil, repo: nil)
            autofix_authorize!(owner: owner, repo: repo)
            remote_url = `git -C #{Shellwords.escape(checkout_path)} config --get remote.origin.url`.strip
            autofix_remote_destination!(remote_url: remote_url, owner: owner, repo: repo)
          end

          def autofix_remote_destination!(remote_url:, owner: nil, repo: nil)
            autofix_authorize!(owner: owner, repo: repo)
            match = remote_url.to_s.strip.match(
              %r{\A(?:https://github\.com/|git@github\.com:)([A-Za-z0-9-]+)/([A-Za-z0-9_.-]+?)(?:\.git)?\z}
            )
            raise Blocked, 'invalid autofix remote' unless match

            remote_owner = match[1]
            remote_repo = match[2]
            raise Blocked, 'autofix remote mismatch' if (owner && owner != remote_owner) || (repo && repo != remote_repo)

            owner ||= remote_owner
            repo ||= remote_repo
            autofix_destination!(owner: owner, repo: repo)
            [owner, repo]
          end

          def autofix_repo_url!(repo_url:, owner: nil, repo: nil)
            match = repo_url.to_s.match(%r{\Ahttps://github\.com/([A-Za-z0-9-]+)/([A-Za-z0-9_.-]+?)(?:\.git)?\z})
            raise Blocked, 'invalid autofix repository URL' unless match
            raise Blocked, 'autofix repository URL mismatch' if (owner && owner != match[1]) || (repo && repo != match[2])

            autofix_destination!(owner: match[1], repo: match[2])
            [match[1], match[2]]
          end
        end
      end
    end
  end
end
