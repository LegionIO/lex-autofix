# frozen_string_literal: true

module Legion
  module Extensions
    module Autofix
      module Actor
        class LogConsumer < Legion::Extensions::Actors::Subscription
          def runner_class = Legion::Extensions::Autofix::Runners::Pipeline
          def runner_function = 'handle_log_event'
          def check_subtask? = true
          def generate_task? = false

          def enabled? # rubocop:disable Legion/Extension/ActorEnabledSideEffects
            defined?(Legion::Settings) && Legion::Settings.dig(:autofix, :enabled) == true
          rescue StandardError => e
            Legion::Logging.warn("autofix actor settings unavailable: #{e.class}")
            false
          end
        end
      end
    end
  end
end
