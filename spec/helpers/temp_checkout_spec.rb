# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'legion/extensions/autofix/helpers/temp_checkout'

RSpec.describe Legion::Extensions::Autofix::Helpers::TempCheckout do
  let(:tmpdir) { Dir.mktmpdir('autofix_spec_') }
  subject(:checkout) { described_class.new(base_dir: tmpdir) }

  after { FileUtils.rm_rf(tmpdir) }

  describe '#initialize' do
    it 'creates the base directory if it does not exist' do
      new_dir = File.join(tmpdir, 'nested', 'autofix')
      described_class.new(base_dir: new_dir)
      expect(File.directory?(new_dir)).to be(true)
    end
  end

  describe '#clone' do
    context 'when git clone succeeds and branch creation succeeds' do
      before do
        allow(subject).to receive(:system).with('git', 'clone', '--depth', '1', 'https://example.com/repo.git',
                                                anything).and_return(true)
        allow(subject).to receive(:system).with('git', '-C', anything, 'checkout', '-b',
                                                'fix-branch').and_return(true)
      end

      it 'returns success: true with a path under base_dir' do
        result = checkout.clone(repo_url: 'https://example.com/repo.git', branch: 'fix-branch')
        expect(result[:success]).to be(true)
        expect(result[:path]).to start_with(tmpdir)
      end
    end

    context 'when git clone fails' do
      before do
        allow(subject).to receive(:system).with('git', 'clone', '--depth', '1', anything,
                                                anything).and_return(false)
      end

      it 'returns success: false with a reason' do
        result = checkout.clone(repo_url: 'https://example.com/repo.git', branch: 'fix-branch')
        expect(result[:success]).to be(false)
        expect(result[:reason]).to eq('git clone failed')
      end
    end

    context 'when git clone succeeds but branch creation fails' do
      before do
        allow(subject).to receive(:system).with('git', 'clone', '--depth', '1', anything,
                                                anything).and_return(true)
        allow(subject).to receive(:system).with('git', '-C', anything, 'checkout', '-b',
                                                anything).and_return(false)
      end

      it 'returns success: false with a reason' do
        result = checkout.clone(repo_url: 'https://example.com/repo.git', branch: 'fix-branch')
        expect(result[:success]).to be(false)
        expect(result[:reason]).to eq('git checkout -b failed')
      end
    end
  end

  describe '#cleanup' do
    context 'with a real directory inside base_dir' do
      let(:dir_to_remove) { File.join(tmpdir, 'some_checkout') }

      before { FileUtils.mkdir_p(dir_to_remove) }

      it 'removes the directory and returns success: true' do
        result = checkout.cleanup(dir_to_remove)
        expect(result[:success]).to be(true)
        expect(File.exist?(dir_to_remove)).to be(false)
      end
    end

    context 'with a path outside base_dir' do
      it 'refuses to delete and returns success: false' do
        outside_path = Dir.mktmpdir('outside_')
        begin
          result = checkout.cleanup(outside_path)
          expect(result[:success]).to be(false)
          expect(result[:reason]).to eq('path is outside base_dir')
          expect(File.exist?(outside_path)).to be(true)
        ensure
          FileUtils.rm_rf(outside_path)
        end
      end
    end

    context 'with a path traversal attempt' do
      it 'refuses to delete a path resolved outside base_dir' do
        traversal = File.join(tmpdir, '..', 'escaped')
        result = checkout.cleanup(traversal)
        expect(result[:success]).to be(false)
        expect(result[:reason]).to eq('path is outside base_dir')
      end
    end
  end

  describe '#apply_edits' do
    let(:checkout_path) { File.join(tmpdir, 'repo') }

    before { FileUtils.mkdir_p(checkout_path) }

    context 'when old string is found in the file' do
      let(:file_path) { File.join(checkout_path, 'app.rb') }

      before { File.write(file_path, "def foo\n  bar\nend\n") }

      it 'replaces the old string with the new string' do
        edits = [{ 'file' => 'app.rb', 'old' => '  bar', 'new' => '  baz' }]
        result = checkout.apply_edits(checkout_path: checkout_path, edits: edits)
        expect(result[:success]).to be(true)
        expect(File.read(file_path)).to include('  baz')
        expect(File.read(file_path)).not_to include('  bar')
      end
    end

    context 'when the old string is not found in the file' do
      let(:file_path) { File.join(checkout_path, 'app.rb') }

      before { File.write(file_path, "def foo\n  bar\nend\n") }

      it 'returns success: false with a reason' do
        edits = [{ 'file' => 'app.rb', 'old' => 'nonexistent string', 'new' => 'replacement' }]
        result = checkout.apply_edits(checkout_path: checkout_path, edits: edits)
        expect(result[:success]).to be(false)
        expect(result[:reason]).to include('old string not found')
      end
    end

    context 'when the file does not exist' do
      it 'returns success: false with a reason' do
        edits = [{ 'file' => 'missing.rb', 'old' => 'anything', 'new' => 'replacement' }]
        result = checkout.apply_edits(checkout_path: checkout_path, edits: edits)
        expect(result[:success]).to be(false)
        expect(result[:reason]).to include('file not found')
      end
    end

    context 'with multiple edits where the second fails' do
      let(:file1) { File.join(checkout_path, 'a.rb') }

      before { File.write(file1, 'original content') }

      it 'stops on the first failure and returns success: false' do
        edits = [
          { 'file' => 'a.rb', 'old' => 'original content', 'new' => 'updated content' },
          { 'file' => 'missing.rb', 'old' => 'x', 'new' => 'y' }
        ]
        result = checkout.apply_edits(checkout_path: checkout_path, edits: edits)
        expect(result[:success]).to be(false)
        expect(result[:reason]).to include('file not found')
      end
    end

    [nil, {}, [], [{ file: 'app.rb', old: 42, new: 'updated' }], [{ file: 'app.rb', old: '', new: 'updated' }]].each do |edits|
      it "rejects malformed edits #{edits.inspect} before modifying files" do
        path = File.join(checkout_path, 'app.rb')
        File.write(path, 'original')

        expect { checkout.apply_edits(checkout_path: checkout_path, edits: edits) }
          .to raise_error(Legion::Extensions::Autofix::Helpers::Privacy::Blocked)
        expect(File.read(path)).to eq('original')
      end
    end

    it 'accepts canonical symbol-keyed edits' do
      path = File.join(checkout_path, 'app.rb')
      File.write(path, 'original')

      result = checkout.apply_edits(checkout_path: checkout_path, edits: [{ file: 'app.rb', old: 'original', new: 'updated' }])

      expect(result[:success]).to be(true)
      expect(File.read(path)).to eq('updated')
    end

    it 'rejects private edit content without modifying files' do
      path = File.join(checkout_path, 'app.rb')
      File.write(path, 'original')

      expect do
        checkout.apply_edits(checkout_path: checkout_path, edits: [{ file: 'app.rb', old: 'original', new: 'alice@example.com' }])
      end.to raise_error(Legion::Extensions::Autofix::Helpers::Privacy::Blocked)
      expect(File.read(path)).to eq('original')
    end
  end

  describe '#read_files' do
    let(:checkout_path) { File.join(tmpdir, 'repo') }

    before { FileUtils.mkdir_p(checkout_path) }

    it 'returns a hash of relative path to file content' do
      File.write(File.join(checkout_path, 'foo.rb'), 'puts :foo')
      result = checkout.read_files(checkout_path: checkout_path, file_paths: ['foo.rb'])
      expect(result['foo.rb']).to eq('puts :foo')
    end

    it 'skips missing files without raising' do
      File.write(File.join(checkout_path, 'exists.rb'), 'hello')
      result = checkout.read_files(checkout_path: checkout_path, file_paths: %w[exists.rb missing.rb])
      expect(result.keys).to contain_exactly('exists.rb')
    end

    it 'caps at 10 files and ignores extras' do
      11.times { |i| File.write(File.join(checkout_path, "file#{i}.rb"), "content#{i}") }
      paths = Array.new(11) { |i| "file#{i}.rb" }
      result = checkout.read_files(checkout_path: checkout_path, file_paths: paths)
      expect(result.size).to eq(10)
    end

    it 'returns an empty hash when no files exist' do
      result = checkout.read_files(checkout_path: checkout_path, file_paths: ['nope.rb'])
      expect(result).to eq({})
    end
  end

  describe 'checkout containment' do
    let(:checkout_path) { File.join(tmpdir, 'repo') }
    let(:outside_path) { File.join(tmpdir, 'outside.rb') }

    before do
      FileUtils.mkdir_p(checkout_path)
      File.write(outside_path, 'outside secret')
      File.symlink(outside_path, File.join(checkout_path, 'escape.rb'))
      File.symlink(tmpdir, File.join(checkout_path, 'escape_dir'))
      FileUtils.mkdir_p(File.join(checkout_path, '.git'))
      File.write(File.join(checkout_path, '.git', 'config'), 'outside secret')
    end

    ['../outside.rb', 'escape.rb', 'escape_dir/outside.rb', '.git/config'].each do |path|
      it "does not read #{path} into an LLM source payload" do
        expect(File).not_to receive(:read)

        expect { checkout.read_files(checkout_path: checkout_path, file_paths: [path]) }
          .to raise_error(Legion::Extensions::Autofix::Helpers::Privacy::Blocked)
      end

      it "does not write #{path} or apply preceding edits" do
        local_path = File.join(checkout_path, 'app.rb')
        File.write(local_path, 'original')
        edits = [
          { file: 'app.rb', old: 'original', new: 'updated' },
          { file: path, old: 'outside secret', new: 'overwritten' }
        ]

        expect { checkout.apply_edits(checkout_path: checkout_path, edits: edits) }
          .to raise_error(Legion::Extensions::Autofix::Helpers::Privacy::Blocked)
        expect(File.read(outside_path)).to eq('outside secret')
        expect(File.read(local_path)).to eq('original')
        expect(File.read(File.join(checkout_path, '.git', 'config'))).to eq('outside secret')
      end
    end
  end
end
