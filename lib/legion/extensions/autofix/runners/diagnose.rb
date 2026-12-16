# frozen_string_literal: true

require_relative '../helpers/privacy'
module Legion
  module Extensions
    module Autofix
      module Runners
        module Diagnose # rubocop:disable Legion/Extension/RunnerIncludeHelpers
          include Legion::Extensions::Autofix::Helpers::Privacy

          def check_github(cluster:, events:, token: nil, org: nil, **)
            selected_events = autofix_cluster_events!(cluster: cluster, events: events)
            configured_org = Legion::Settings.dig(:autofix, :github, :org)
            org ||= configured_org
            repo = cluster[:suggested_repo]
            autofix_destination!(owner: org, repo: repo)
            token ||= Legion::Settings.dig(:autofix, :github, :token)
            exception_class = selected_events.first[:exception_class] || 'unknown'
            client = Legion::Extensions::Github::Client.new(token: token)
            search_result = client.search_issues(
              query: autofix_sanitize(
                value: "repo:#{org}/#{repo} is:open label:autofix #{exception_class}"
              )
            )
            items = search_result.dig(:result, :items) || []

            result = if items.any?
                       update_existing_issue(client: client, issue: items.first, events: selected_events,
                                             org: org, repo: repo)
                     else
                       ctx = build_issue_context(cluster: cluster, events: selected_events,
                                                 exception_class: exception_class)
                       open_new_issue(client: client, cluster: cluster, org: org, repo: repo, ctx: ctx)
                     end

            result.merge(org: org, repo: repo, cluster: cluster, events: selected_events)
          rescue StandardError => e
            autofix_failure(error: e)
          end

          private

          def update_existing_issue(client:, issue:, events:, org:, repo:)
            issue_number = issue[:number]
            issue_body   = issue[:body].to_s
            caller_locations = events.map { |e| "#{e[:caller_file]}:#{e[:caller_line]}" }
            new_locations = caller_locations.reject { |loc| issue_body.include?(loc) }

            if new_locations.any?
              comment_body = autofix_sanitize(
                value: "**Additional caller locations observed:**\n\n" \
                       "#{new_locations.map { |location| "- #{location}" }.join("\n")}"
              )
              client.create_comment(owner: org, repo: repo, issue_number: issue_number, body: comment_body)
              { success: true, action: :commented, issue_number: issue_number }
            else
              { success: true, action: :skipped, issue_number: issue_number }
            end
          end

          def build_issue_context(cluster:, events:, exception_class:)
            first = events.first
            {
              exception_class:  exception_class,
              caller_locations: events.map { |e| "#{e[:caller_file]}:#{e[:caller_line]}" },
              occurrences:      events.size,
              first_seen:       first[:first_seen] || 'unknown',
              message:          first[:message],
              backtrace_lines:  Array(first[:backtrace]).first(5).map { |line| "    #{line}" }.join("\n"),
              diagnosis:        cluster[:diagnosis] || cluster[:summary]
            }
          end

          def open_new_issue(client:, cluster:, org:, repo:, ctx:)
            body = <<~BODY
              ## autofix report

              **Exception**: `#{ctx[:exception_class]}`
              **Source**: #{ctx[:caller_locations].first}
              **Occurrences**: #{ctx[:occurrences]}
              **First seen**: #{ctx[:first_seen]}

              ### Error Details

              ```
              #{ctx[:message]}
              ```

              ### Backtrace (top 5)

              ```
              #{ctx[:backtrace_lines]}
              ```

              ### Caller Locations

              #{ctx[:caller_locations].map { |l| "- #{l}" }.join("\n")}

              ### Diagnosis

              #{ctx[:diagnosis]}
            BODY
            body = autofix_sanitize(value: body)

            result = client.create_issue(
              owner:  org,
              repo:   repo,
              title:  autofix_sanitize(value: "autofix: #{cluster[:summary]}"),
              body:   body,
              labels: ['autofix']
            )

            issue_data = result[:result] || {}
            { success: true, action: :created, issue_number: issue_data[:number], url: issue_data[:html_url] }
          end
        end
      end
    end
  end
end
