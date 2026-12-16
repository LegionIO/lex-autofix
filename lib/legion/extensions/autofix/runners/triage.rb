# frozen_string_literal: true

require_relative '../helpers/privacy'

module Legion
  module Extensions
    module Autofix
      module Runners
        module Triage # rubocop:disable Legion/Extension/RunnerIncludeHelpers
          include Legion::Extensions::Autofix::Helpers::Privacy

          def batch_triage(events:, **)
            return { success: false, reason: 'autofix is disabled' } unless autofix_enabled?
            return { success: false, reason: 'no events to triage' } if events.empty?

            autofix_events!(events: events)

            safe_events = autofix_sanitize(value: events)
            prompt = Helpers::Prompts.triage(safe_events)
            schema = Helpers::Prompts.triage_schema

            result = Legion::LLM.structured(
              messages: [{ role: 'user', content: prompt }],
              schema:   schema,
              caller:   { extension: 'lex-autofix', operation: 'triage' }
            )

            clusters = result[:clusters] || []
            clusters.each { |cluster| autofix_cluster_events!(cluster: cluster, events: events) }
            actionable, non_actionable = clusters.partition { |c| c[:actionable] }

            { success: true, clusters: clusters, actionable: actionable, non_actionable: non_actionable }
          rescue StandardError => e
            autofix_failure(error: e)
          end
        end
      end
    end
  end
end
