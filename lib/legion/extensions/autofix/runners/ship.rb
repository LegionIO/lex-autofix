# frozen_string_literal: true

require 'shellwords'
require_relative '../helpers/privacy'

module Legion
  module Extensions
    module Autofix
      module Runners
        module Ship # rubocop:disable Legion/Extension/RunnerIncludeHelpers
          include Legion::Extensions::Autofix::Helpers::Privacy

          def commit_and_push(checkout_path:, branch:, message:, edited_files:, owner: nil, repo: nil)
            remote_owner, remote_repo = autofix_checkout_destination!(checkout_path: checkout_path, owner: owner, repo: repo)
            owner ||= remote_owner
            repo ||= remote_repo
            autofix_branch!(branch: branch, owner: owner, repo: repo)
            safe_message = autofix_sanitize(value: message)
            raise Legion::Extensions::Autofix::Helpers::Privacy::Blocked, 'autofix message contains private data' unless safe_message == message

            push_urls = `git -C #{Shellwords.escape(checkout_path)} remote get-url --push --all origin`.lines.map(&:strip)
            raise Legion::Extensions::Autofix::Helpers::Privacy::Blocked, 'autofix push destination missing' if push_urls.empty?

            push_urls.each { |url| autofix_remote_destination!(remote_url: url, owner: owner, repo: repo) }
            edited_files = autofix_publication_files!(checkout_path: checkout_path, edited_files: edited_files)

            Dir.chdir(checkout_path) do
              return { success: false, reason: 'git add failed' } unless system('git', '--literal-pathspecs', 'add', '--', *edited_files)
              unless system('git', '--literal-pathspecs', 'commit', '--only', '-m', safe_message, '--', *edited_files)
                return { success: false, reason: 'git commit failed' }
              end
              return { success: false, reason: 'git push failed' } unless system('git', 'push', '-u', 'origin', branch)
            end

            { success: true }
          end

          def open_pr(owner:, repo:, branch:, title:, body:, token:)
            autofix_branch!(branch: branch, owner: owner, repo: repo)
            client = Legion::Extensions::Github::Client.new(token: token)
            result = client.create_pull_request(
              owner: owner,
              repo:  repo,
              title: autofix_sanitize(value: title),
              head:  branch,
              base:  'main',
              body:  autofix_sanitize(value: body),
              draft: true
            )
            pr = result[:result] || result
            { success: true, pr_number: pr[:number], url: pr[:html_url] }
          rescue StandardError => e
            autofix_failure(error: e)
          end

          def ship(checkout_path:, branch:, issue_number:, summary:, edited_files:, owner: nil, repo: nil, # rubocop:disable Metrics/ParameterLists
                   token: nil, org: nil, checkout_dir: nil, **)
            owner ||= org || Legion::Settings.dig(:autofix, :github, :org)
            autofix_destination!(owner: owner, repo: repo)
            token ||= Legion::Settings.dig(:autofix, :github, :token)
            commit_result = commit_and_push(
              checkout_path: checkout_path,
              edited_files:  edited_files,
              branch:        branch,
              message:       autofix_sanitize(value: "fix: #{summary}"),
              owner:         owner,
              repo:          repo
            )
            return commit_result unless commit_result[:success]

            pr_result = open_pr(
              owner:  owner,
              repo:   repo,
              branch: branch,
              title:  "fix: #{summary}",
              body:   "Closes ##{issue_number}\n\nAutomated fix by lex-autofix.",
              token:  token
            )

            tc_opts = checkout_dir ? { base_dir: checkout_dir } : {}
            Helpers::TempCheckout.new(**tc_opts).cleanup(checkout_path)

            pr_result
          rescue StandardError => e
            autofix_failure(error: e)
          end
        end
      end
    end
  end
end
