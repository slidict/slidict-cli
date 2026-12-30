# frozen_string_literal: true

require "open3"
require "tmpdir"
require "yaml"

module GemPushWorkflow
  WORKFLOW_PATH = File.expand_path("../../.github/workflows/gem-push.yml", __dir__)

  module_function

  def load_workflow
    YAML.load_file(WORKFLOW_PATH)
  end

  def build_job
    load_workflow.fetch("jobs").fetch("build")
  end

  def steps
    build_job.fetch("steps")
  end

  def step(name)
    steps.find { |item| item["name"] == name }
  end

  def run_git(dir, *args)
    output, status = Open3.capture2e("git", "-C", dir, *args)
    raise "git #{args.join(" ")} failed: #{output}" unless status.success?

    output.strip
  end

  def commit_file(dir, filename, content, message)
    File.write(File.join(dir, filename), content)
    run_git(dir, "add", filename)
    run_git(dir, "commit", "-m", message)
    run_git(dir, "rev-parse", "HEAD")
  end

  def init_main_repo(dir)
    run_git(dir, "init", "-b", "main")
    run_git(dir, "config", "user.name", "Test")
    run_git(dir, "config", "user.email", "test@example.com")
    first_sha = commit_file(dir, "file.txt", "v1\n", "first")
    second_sha = commit_file(dir, "file.txt", "v2\n", "second")
    [first_sha, second_sha]
  end

  def create_branch_commit(dir, branch)
    run_git(dir, "checkout", "-b", branch)
    sha = commit_file(dir, "evil.txt", "boom\n", "fork commit")
    run_git(dir, "checkout", "main")
    sha
  end

  def run_verify_step(dir, trigger_sha)
    script = step("Verify triggering commit is on main").fetch("run")
    Open3.capture2e({ "TRIGGER_SHA" => trigger_sha }, "bash", "-c", script, chdir: dir)
  end
end

RSpec.describe "gem-push.yml triggers and permissions" do
  let(:workflow) { GemPushWorkflow.load_workflow }
  let(:job) { GemPushWorkflow.build_job }

  it "restricts workflow_run triggers to main" do
    # YAML 1.1 parses the `on:` key as boolean true.
    trigger = workflow.fetch(true).fetch("workflow_run")
    expect(trigger).to eq("workflows" => ["Changelog"], "types" => ["completed"], "branches" => ["main"])
  end

  it "rejects fork PRs and non-push events in the job condition" do
    condition = job.fetch("if")
    expect(condition).to include(
      "github.event.workflow_run.conclusion == 'success'",
      "github.event.workflow_run.event == 'push'",
      "github.event.workflow_run.head_branch == 'main'",
      "github.event.workflow_run.head_repository.full_name == github.repository",
      "github.event.workflow_run.path == '.github/workflows/changelog.yml'"
    )
  end

  it "grants no top-level permissions and scopes write permissions to the job" do
    expect(workflow.fetch("permissions")).to eq({})
    expect(job.fetch("permissions")).to eq("contents" => "write", "packages" => "write")
  end
end

RSpec.describe "gem-push.yml checkout and build isolation" do
  let(:steps) { GemPushWorkflow.steps }

  it "checks out main using a pinned v7.0.1 checkout action without persisting credentials" do
    checkout = GemPushWorkflow.step("Check out main")
    expect(checkout.fetch("uses")).to eq("actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1")
    expect(checkout.fetch("with")).to eq("ref" => "refs/heads/main", "fetch-depth" => 0,
                                         "persist-credentials" => false)
  end

  it "builds the gem in a dedicated step with no credentials before publishing" do
    build = GemPushWorkflow.step("Build gem")
    gpr = GemPushWorkflow.step("Publish to GPR")
    rubygems = GemPushWorkflow.step("Publish to RubyGems")

    expect(build.fetch("run")).to eq("gem build slidict.gemspec")
    expect(build["env"]).to be_nil
    expect(steps.index(build)).to be < steps.index(gpr)
    expect(steps.index(build)).to be < steps.index(rubygems)
    expect([gpr.fetch("run"), rubygems.fetch("run")]).to all(satisfy { |s| !s.include?("gem build") })
  end
end

RSpec.describe "gem-push.yml triggering commit verification" do
  it "accepts and checks out a commit on main" do
    Dir.mktmpdir do |dir|
      first_sha, _second_sha = GemPushWorkflow.init_main_repo(dir)
      output, status = GemPushWorkflow.run_verify_step(dir, first_sha)
      expect(status).to be_success, output
      expect(GemPushWorkflow.run_git(dir, "rev-parse", "HEAD")).to eq(first_sha)
    end
  end

  it "rejects a commit from another branch that is not on main" do
    Dir.mktmpdir do |dir|
      GemPushWorkflow.init_main_repo(dir)
      fork_sha = GemPushWorkflow.create_branch_commit(dir, "fork-pr")
      output, status = GemPushWorkflow.run_verify_step(dir, fork_sha)
      expect(status).not_to be_success
      expect(output).to include("not an ancestor of main")
    end
  end

  it "rejects nonexistent or malformed commit SHAs" do
    Dir.mktmpdir do |dir|
      GemPushWorkflow.init_main_repo(dir)
      _, status_missing = GemPushWorkflow.run_verify_step(dir, "0" * 40)
      _, status_invalid = GemPushWorkflow.run_verify_step(dir, "main")
      expect([status_missing, status_invalid]).to all(satisfy { |s| !s.success? })
    end
  end
end
