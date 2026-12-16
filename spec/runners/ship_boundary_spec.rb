# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'tmpdir'
require 'legion/extensions/autofix/runners/ship'

RSpec.describe Legion::Extensions::Autofix::Runners::Ship do
  subject(:host) { Object.new.extend(described_class) }

  let(:checkout_path) { Dir.mktmpdir('autofix_ship_') }
  let(:branch) { 'autofix/42-safe' }
  let(:options) { { checkout_path: checkout_path, branch: branch, message: 'fix worker', edited_files: ['app.rb'] } }

  def git_fixture(*)
    output, error, status = Open3.capture3('git', *, chdir: checkout_path)
    raise error unless status.success?

    output
  end

  before do
    git_fixture('init', '--quiet')
    git_fixture('config', 'user.name', 'Test Author')
    git_fixture('config', 'user.email', 'test@example.com')
    git_fixture('config', 'commit.gpgsign', 'false')
    git_fixture('config', 'core.hooksPath', File::NULL)
    git_fixture('remote', 'add', 'origin', 'https://github.com/LegionIO/lex-foo.git')
    File.write(File.join(checkout_path, 'app.rb'), 'original')
    File.write(File.join(checkout_path, 'other.rb'), 'unrelated')
    git_fixture('add', '--', 'app.rb', 'other.rb')
    git_fixture('commit', '--quiet', '-m', 'fixture')
    git_fixture('checkout', '--quiet', '-b', branch)
    File.write(File.join(checkout_path, 'app.rb'), 'updated')
    allow(host).to receive(:system).and_wrap_original do |original, *args|
      args.first(2) == %w[git push] ? true : original.call(*args)
    end
  end

  after { FileUtils.rm_rf(checkout_path) }

  it 'commits only owned files and preserves unrelated staged and untracked files' do
    File.write(File.join(checkout_path, 'other.rb'), 'private unrelated change')
    File.write(File.join(checkout_path, 'generated.txt'), 'private generated output')
    git_fixture('add', '--', 'other.rb')

    expect(host.commit_and_push(**options)[:success]).to be(true)

    expect(git_fixture('show', 'HEAD:app.rb')).to eq('updated')
    expect(git_fixture('show', 'HEAD:other.rb')).to eq('unrelated')
    expect(git_fixture('diff', '--cached', '--name-only').lines.map(&:strip)).to eq(['other.rb'])
    expect(git_fixture('ls-files', '--', 'generated.txt')).to be_empty
    expect(host).to have_received(:system).with('git', 'push', '-u', 'origin', branch)
  end

  [
    ['remote.origin.pushurl', 'https://github.com/LegionIO/lex-other.git'],
    ['url.https://github.com/LegionIO/lex-other.git.pushInsteadOf', 'https://github.com/LegionIO/lex-foo.git']
  ].each do |key, value|
    it "rejects an unauthorized effective push destination through #{key}" do
      git_fixture('config', key, value)
      before_head = git_fixture('rev-parse', 'HEAD')

      expect { host.commit_and_push(**options) }.to raise_error(Legion::Extensions::Autofix::Helpers::Privacy::Blocked)

      expect(git_fixture('rev-parse', 'HEAD')).to eq(before_head)
      expect(host).not_to have_received(:system)
    end
  end

  it 'checks every push URL, not only the first' do
    git_fixture('config', '--add', 'remote.origin.pushurl', 'https://github.com/LegionIO/lex-foo.git')
    git_fixture('config', '--add', 'remote.origin.pushurl', 'https://github.com/LegionIO/lex-other.git')

    expect { host.commit_and_push(**options) }.to raise_error(Legion::Extensions::Autofix::Helpers::Privacy::Blocked)
    expect(host).not_to have_received(:system)
  end

  it 'denies an unapproved fetch destination before any commit or push' do
    git_fixture('remote', 'set-url', 'origin', 'https://github.com/LegionIO/lex-other.git')

    expect { host.commit_and_push(**options) }.to raise_error(Legion::Extensions::Autofix::Helpers::Privacy::Blocked)
    expect(host).not_to have_received(:system)
  end

  it 'rejects private commit messages before any Git mutation' do
    expect { host.commit_and_push(**options, message: 'contact alice@example.com') }
      .to raise_error(Legion::Extensions::Autofix::Helpers::Privacy::Blocked)
    expect(host).not_to have_received(:system)
  end

  it 'rejects private content introduced after model validation' do
    File.write(File.join(checkout_path, 'app.rb'), 'contact alice@example.com')

    expect { host.commit_and_push(**options) }.to raise_error(Legion::Extensions::Autofix::Helpers::Privacy::Blocked)
    expect(host).not_to have_received(:system)
  end

  it 'rejects directory selections rather than sweeping unrelated files' do
    expect { host.commit_and_push(**options, edited_files: ['.']) }
      .to raise_error(Legion::Extensions::Autofix::Helpers::Privacy::Blocked)
    expect(host).not_to have_received(:system)
  end

  it 'rejects untracked files rather than publishing unchecked content' do
    File.write(File.join(checkout_path, 'generated.txt'), 'private generated output')

    expect { host.commit_and_push(**options, edited_files: ['generated.txt']) }
      .to raise_error(Legion::Extensions::Autofix::Helpers::Privacy::Blocked)
    expect(host).not_to have_received(:system)
  end

  {
    'git add failed'    => ['git', '--literal-pathspecs', 'add', '--', 'app.rb'],
    'git commit failed' => ['git', '--literal-pathspecs', 'commit', '--only', '-m', 'fix worker', '--', 'app.rb'],
    'git push failed'   => ['git', 'push', '-u', 'origin', 'autofix/42-safe']
  }.each do |reason, command|
    it "reports #{reason} without claiming publication" do
      allow(host).to receive(:system).with(*command).and_return(false)

      expect(host.commit_and_push(**options)).to eq(success: false, reason: reason)
      expect(host).not_to have_received(:system).with('git', 'push', '-u', 'origin', branch) unless reason == 'git push failed'
    end
  end
end
