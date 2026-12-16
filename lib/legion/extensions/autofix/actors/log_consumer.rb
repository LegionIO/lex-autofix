# frozen_string_literal: true

require 'legion/extensions/autofix/helpers/privacy'

module Legion
  module Extensions
    module Autofix
      module Actor
        class LogConsumer < Legion::Extensions::Actors::Subscription
          include Legion::Extensions::Autofix::Helpers::Privacy

          def runner_class = Legion::Extensions::Autofix::Runners::Pipeline
          def runner_function = 'handle_log_event'
          def check_subtask? = true
          def generate_task? = false

          def enabled? # rubocop:disable Legion/Extension/ActorEnabledSideEffects
            Legion::Settings.dig(:autofix, :enabled) == true
          rescue StandardError => e
            autofix_log(error: e, context: 'autofix actor settings unavailable')
            false
          end
        end
      end
    end
  end
end
