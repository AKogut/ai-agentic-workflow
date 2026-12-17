# Why a workflow run failed, from the text of its failed jobs. Every signature
# here was read off a real failure, and scripts/run-cause.sh supplies the text.
# Input: {jobs: [{errors: [line], log: text or null}]}, where errors are the
# job's failure annotations and ##[error] lines, and log is the end of its log,
# or null when it was not read. Output: {kind, signature}, the signature's name
# and never the text, because a log is untrusted and must not reach a report.
# security-update-not-possible adds packages, the plain names in Dependabot's
# table (table_packages), which collect.sh only matches against the run's title
# and keeps out of the cause it records.
#
#   credentials  GitHub refused a token: a retry cannot fix it
#   infra        the runner or the toolchain failed: a retry can clear it, or a
#                fresh run where signals.jq says a retry cannot (a Pages deploy)
#   external     a service outside the repository failed
#   dependabot   Dependabot could not make an update: a retry gives the same
#                answer, and a fix that lifts the package clears it
#   unknown      nothing here explains it, which is the default
#
# A signature on `errors` is anchored, because a test suite can log the same
# words: restful-booker's own API answers "Bad credentials" to a wrong password.
def signatures: [
  # flakemetry release, 41462782379: changesets/action with RELEASE_PAT.
  {name: "github-bad-credentials", kind: "credentials", in: "errors",
   pattern: "^Bad credentials - https://docs\\.github\\.com/rest"},
  # flakemetry release, 41840530609 and 42602775016: the workflow's own check of
  # RELEASE_PAT. Only a 401: any other status says nothing about the token.
  {name: "release-token-rejected", kind: "credentials", in: "errors",
   pattern: "^GitHub answered 401\\. No version pull request can open until it is rotated"},
  # mobile Appium E2E, 41474808279: android-emulator-runner gave up.
  {name: "android-emulator-boot-timeout", kind: "infra", in: "errors",
   pattern: "^Timeout waiting for emulator to boot\\.$"},
  # mobile Nightly E2E, 44511338793: `simctl bootstatus` ended the boot with
  # status 4294967295, and xcodebuild then found no simulator with the UDID the
  # job had just picked. Both are needed: a destination that names no simulator
  # on a booted runner is the workflow's own mistake.
  {name: "ios-simulator-boot-failed", kind: "infra", in: "log",
   pattern: "Status=4294967295, isTerminal=YES[\\s\\S]*?xcodebuild: error: Unable to find a device matching the provided destination specifier:\\n\\s*\\{ platform:iOS Simulator, id:[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12} \\}"},
  # mobile Nightly E2E, 41457905719: sdkmanager got a broken system image.
  {name: "android-sdk-corrupt-download", kind: "infra", in: "log",
   pattern: "An error occurred while preparing SDK package .*: Error reading Zip content"},
  # ephemeral Ephemeral environment, 41308918930: one image of five did not load
  # into the kind node, and the other cluster jobs on that commit passed.
  {name: "kind-image-not-loaded", kind: "infra", in: "errors",
   pattern: " is not in the image store of [a-z0-9-]+$"},
  # ephemeral Ephemeral environment, 36865479607 and 36865383596: quay.io refused
  # a pull for a whole batch of runs on 1 Oct.
  {name: "registry-pull-refused", kind: "external", in: "log",
   pattern: "docker: Error response from daemon: unauthorized: access to the requested resource is not authorized"},
  # restful Report, 41429170737: the live demo answered 500 until the wait ran out.
  {name: "live-platform-not-ready", kind: "external", in: "log",
   pattern: "Restful Booker Platform is not ready after [0-9]+ attempts"},
  # mobile Nightly E2E, 42468767207: the Gradle wrapper got a 504 from Gradle's
  # distribution server. Only a 5xx: a wrong version answers 404, and that is a bug.
  {name: "gradle-download-5xx", kind: "external", in: "errors",
   pattern: "^Exception in thread \"main\" java\\.io\\.IOException: Server returned HTTP response code: 5[0-9]{2} for URL: https://services\\.gradle\\.org/"},
  # mobile Nightly E2E, 50017950373: Maven Central refused one request of the
  # Gradle build with a 429, and the next Android build, half an hour later,
  # passed. Only inside the failure Gradle reports: a 429 the build got past
  # does not explain a job that failed later.
  {name: "maven-central-429", kind: "external", in: "log",
   pattern: "FAILURE: Build failed with an exception\\.(?:(?!\\nBUILD FAILED)[\\s\\S])*?\\n *> Could not (?:HEAD|GET) 'https://repo\\.maven\\.apache\\.org/maven2/[^'\\n]+'\\. Received status code 429 from server"},
  # mobile Nightly E2E, 42468767207 (ruby/setup-ruby), and restful Performance,
  # 42476973322 (grafana/setup-k6): a release download still answered 504 after
  # the action's own retries.
  {name: "tool-download-5xx", kind: "external", in: "errors",
   pattern: "^(Error: )?Unexpected HTTP response: 5[0-9]{2}$"},
  # ephemeral Fleet, 47911550013: the report's own client got a 502 from GitHub's
  # API on one call, and the retry passed. Only a 5xx: a 4xx is the call's own
  # mistake or a missing permission, and a retry gives the same answer.
  {name: "github-api-5xx", kind: "external", in: "log",
   pattern: "GET https://api\\.github\\.com/[^ ]+ failed: 5[0-9]{2}\\b"},
  # ephemeral Ephemeral environment, 42583637532 and 42583153204: helm/kind-action
  # downloaded something other than the binary or its checksum file.
  {name: "kind-download-corrupt", kind: "external", in: "log",
   pattern: "kind-linux-[a-z0-9]+: FAILED|sha256sum: 'standard input': no properly formatted checksum lines found"},
  # playwright Smoke Run, 45407221729, and restful Report, 45401302163, half an
  # hour apart: actions/deploy-pages did not find the artifact the same run had
  # just uploaded, and both had passed the day before.
  {name: "pages-artifact-missing", kind: "infra", in: "errors",
   pattern: "^(Error: )?No artifacts named \"[^\"]+\" were found for this workflow run\\. Ensure artifacts are uploaded with actions/upload-artifact"},
  # The same two runs, retried: the retry uploads its own artifact next to the
  # first one, and deploy-pages refuses two of the same name, so a retry of a
  # Pages deploy can never pass.
  {name: "pages-artifact-duplicate", kind: "infra", in: "errors",
   pattern: "^(Error: )?Multiple artifacts named \"[^\"]+\" were unexpectedly found for this workflow run\\. Artifact count is [0-9]+\\.$"},
  # flakemetry Dependabot Updates, 47668441688 and 47686477241: mocha held glob
  # at 8, and an override held minimatch at 11.0.9, so no security update could
  # be made. Only when every error in Dependabot's table is this one.
  {name: "security-update-not-possible", kind: "dependabot", in: "log",
   pattern: "Dependabot encountered '[0-9]+' error\\(s\\) during execution(?![\\s\\S]*\\n\\| (?!security_update_not_possible |Type )[a-z_]+ +\\|)[\\s\\S]*?\\n\\| security_update_not_possible +\\|"}
];

# The packages Dependabot's table of errors names, from its "dependency-name"
# rows after the last "Dependabot encountered" line. Only a name in the
# characters npm, RubyGems or an action allows is kept, so nothing else from
# the log comes out, and collect.sh keeps a name only when the run's own title
# named it too. A group's security update names several packages in its title,
# and this says which of them Dependabot could not update.
def table_packages:
  (.log // "") as $log
  | ($log | [match("Dependabot encountered '[0-9]+' error\\(s\\) during execution"; "g")] | last) as $m
  | if $m == null then []
    else [$log[$m.offset:] | scan("\\n\\|[^\\n]*?\"dependency-name\": \"([^\"\\n]{1,214})\"") | .[0]
        | select(test("^[A-Za-z0-9._@/~-]+$"))] | unique
    end;

def job_cause:
  . as $job
  | ([signatures[] | . as $s
      | select(if $s.in == "errors" then any($job.errors[]?; test($s.pattern))
               else ($job.log // "" | test($s.pattern)) end)][0]) as $hit
  | if $hit == null then {kind: "unknown", signature: null}
    elif $hit.name == "security-update-not-possible" then
      {kind: $hit.kind, signature: $hit.name, packages: ($job | table_packages)}
    else {kind: $hit.kind, signature: $hit.name} end;

# A run is only as explained as its least explained job, so one job with a real
# failure next to one that lost its emulator is unknown, and no retry leans on
# it. A refused token outranks that, because no retry can pass it.
def rank: {credentials: 0, unknown: 1, dependabot: 2, external: 3, infra: 4}[.kind];

[(.jobs // [])[] | job_cause] | sort_by(rank) | .[0] // {kind: "unknown", signature: null}
