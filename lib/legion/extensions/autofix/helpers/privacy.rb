# frozen_string_literal: true

require 'digest'
require 'legion/logging/helper'
require 'open3'
require 'shellwords'
require 'legion/extensions/autofix/settings'
module Legion
  module Extensions
    module Autofix
      module Helpers
        module Privacy
          include Legion::Logging::Helper
          extend Legion::Logging::Helper

          class Blocked < StandardError; end

          module_function

          def autofix_log(error:, context:)
            # Redaction itself can fail. Preserve stack line numbers, never raw paths or messages.
            safe_error = StandardError.new("autofix operation failed (#{error.class})")
            safe_error.set_backtrace(Array(error.backtrace).map { |frame| "[path withheld]:#{frame[/:(\d+)(?::in |$)/, 1] || '?'}" })
            handle_exception(safe_error, level: :warn, operation: context)
          end

          def autofix_enabled?
            Legion::Settings.dig(:autofix, :enabled) == true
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
            autofix_log(error: error, context: 'autofix operation failed')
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
            raise Blocked, 'invalid autofix issue number' unless issue_number.is_a?(Integer) && issue_number.positive?

            digest = Digest::SHA256.hexdigest("#{owner}/#{repo}/#{issue_number}")[0, 16]
            "autofix/#{issue_number}-#{digest}"
          end

          def autofix_edits!(edits:)
            raise Blocked, 'invalid autofix edits' unless edits.is_a?(Array) && !edits.empty? && edits.all?(Hash)

            edits = edits.map { |edit| edit.transform_keys(&:to_s) }
            fields = %w[file old new]
            unless edits.all? { |edit| fields.all? { |key| edit[key].is_a?(String) } && !edit['file'].empty? && !edit['old'].empty? }
              raise Blocked, 'invalid autofix edit fields'
            end

            safe_edits = autofix_sanitize(value: edits)
            raise Blocked, 'autofix edits contain private data' unless safe_edits == edits

            edits
          end

          def autofix_checkout_file!(checkout_path:, relative_path:)
            unless relative_path.is_a?(String) && !relative_path.empty? && !relative_path.start_with?('/') &&
                   !relative_path.include?("\0") && !relative_path.split('/').intersect?(%w[.. .git])
              raise Blocked, 'invalid autofix file path'
            end

            root = ::File.realpath(checkout_path)
            path = ::File.expand_path(relative_path, root)
            raise Blocked, 'autofix file is outside checkout' unless path.start_with?("#{root}/")

            raise Blocked, 'autofix symlink is outside checkout' if ::File.exist?(path) && !::File.realpath(path).start_with?("#{root}/")

            path
          end

          def autofix_publication_files!(checkout_path:, edited_files:)
            raise Blocked, 'autofix edited files missing' unless edited_files.is_a?(Array) && !edited_files.empty?

            edited_files.each do |path|
              resolved_path = autofix_checkout_file!(checkout_path: checkout_path, relative_path: path)
              raise Blocked, 'autofix file missing' unless ::File.file?(resolved_path)
              raise Blocked, 'autofix file path contains private data' unless autofix_sanitize(value: path) == path
            end
            _, tracked = Open3.capture2e('git', '-C', checkout_path, '--literal-pathspecs', 'ls-files', '--error-unmatch', '--', *edited_files)
            raise Blocked, 'autofix files must be tracked' unless tracked.success?

            patch, status = Open3.capture2e('git', '-C', checkout_path, '--literal-pathspecs', 'diff',
                                            '--no-ext-diff', '--no-textconv', '--unified=0', 'HEAD', '--', *edited_files)
            raise Blocked, 'autofix patch is unsafe' unless status.success? && autofix_sanitize(value: patch) == patch

            edited_files
          end

          def autofix_checkout_destination!(checkout_path:, owner: nil, repo: nil)
            autofix_authorize!(owner: owner, repo: repo)
            remote_url = `git -C #{Shellwords.escape(checkout_path)} remote get-url origin`.strip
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
