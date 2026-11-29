import gantry/config
import gantry/github.{
  Behind, Blocked, Clean, Closed, Denied, Draft, Merged, Open, Pending,
  Permitted, Ready, Undetermined,
}
import gantry_core/ci
import gleam/option.{None, Some}
import gleam/string

const rest_body =
  "{\"state\":\"open\",\"draft\":false,\"mergeable_state\":\"clean\",\"head\":{\"sha\":\"aaaa\"},\"base\":{\"ref\":\"main\",\"repo\":{\"default_branch\":\"main\"}}}"

const graphql_body =
  "{\"data\":{\"repository\":{\"defaultBranchRef\":{\"name\":\"main\"},\"pullRequest\":{\"headRefOid\":\"aaaa\",\"baseRefName\":\"main\",\"state\":\"OPEN\",\"isDraft\":false,\"mergeStateStatus\":\"CLEAN\"}}}}"

pub fn rest_and_graphql_decode_to_the_same_pull_test() {
  let assert Ok(rest) = github.parse_rest(rest_body)
  let assert Ok(graphql) = github.parse_graphql(graphql_body)
  assert rest == graphql
  assert rest.state == Open
  assert rest.readiness == Ready
  assert rest.mergeability == Clean
}

pub fn unknown_wire_values_fail_to_decode_test() {
  let weird_state = "\"state\":\"open\""
  let assert Error(Nil) =
    github.parse_rest(
      rest_body
      |> replace(weird_state, "\"state\":\"frozen\""),
    )
  let assert Error(Nil) =
    github.parse_graphql(
      graphql_body
      |> replace("CLEAN", "SPARKLY"),
    )
}

pub fn rest_without_a_merge_state_is_undetermined_test() {
  let body = replace(rest_body, "\"mergeable_state\":\"clean\",", "")
  let assert Ok(pull) = github.parse_rest(body)
  assert pull.mergeability == Undetermined
}

pub fn graphql_merged_state_decodes_test() {
  let assert Ok(pull) =
    github.parse_graphql(replace(graphql_body, "\"OPEN\"", "\"MERGED\""))
  assert pull.state == Merged
}

fn current() -> github.Pull {
  let assert Ok(pull) = github.parse_graphql(graphql_body)
  pull
}

pub fn a_current_clean_pull_is_permitted_test() {
  assert github.landing_verdict(current(), "main", "aaaa", config.DefaultBranch)
    == Permitted
}

pub fn a_settled_policy_failure_is_a_denial_test() {
  let denied = fn(pull) {
    case github.landing_verdict(pull, "main", "aaaa", config.DefaultBranch) {
      Denied(_) -> True
      Permitted | Pending -> False
    }
  }
  assert denied(github.Pull(..current(), state: Closed))
  assert denied(github.Pull(..current(), state: Merged))
  assert denied(github.Pull(..current(), head: "bbbb"))
  assert denied(github.Pull(..current(), base: "release"))
  assert denied(github.Pull(..current(), readiness: Draft))
  assert denied(github.Pull(..current(), mergeability: Blocked))
  assert denied(github.Pull(..current(), mergeability: Behind))
}

pub fn an_uncomputed_merge_state_stays_pending_test() {
  let pull = github.Pull(..current(), mergeability: Undetermined)
  assert github.landing_verdict(pull, "main", "aaaa", config.DefaultBranch)
    == Pending
}

pub fn narrowed_branch_policy_denies_only_the_default_target_test() {
  let pull = github.Pull(..current(), default_branch: "trunk")
  let default =
    github.landing_verdict(pull, "main", "aaaa", config.DefaultBranch)
  assert default
    == Denied("registered branch is no longer the repository default")
  assert github.landing_verdict(pull, "main", "aaaa", config.RegisteredBranch)
    == Permitted
}

fn replace(text: String, from: String, to: String) -> String {
  string.replace(text, from, to)
}

pub fn an_open_pulls_listing_names_forks_and_drafts_test() {
  let body =
    "[{\"number\":7,\"draft\":false,\"head\":{\"sha\":\"a1\",\"repo\":{\"full_name\":\"Owner/Project\"}}},
      {\"number\":8,\"draft\":true,\"head\":{\"sha\":\"b2\",\"repo\":{\"full_name\":\"someone/project\"}}},
      {\"number\":9,\"draft\":false,\"head\":{\"sha\":\"c3\",\"repo\":null}}]"
  assert github.parse_pulls(body, "owner/project")
    == Ok([
      ci.Pull(7, "a1", ci.Ready, ci.Upstream),
      ci.Pull(8, "b2", ci.Drafting, ci.Fork),
      ci.Pull(9, "c3", ci.Ready, ci.Fork),
    ])
}

pub fn a_comment_names_its_pull_through_its_link_test() {
  let body =
    "[{\"id\":3,\"html_url\":\"https://github.com/o/p/pull/12#issuecomment-3\",\"user\":{\"login\":\"m\"},\"body\":\"/gantry check\"},
      {\"id\":2,\"html_url\":\"https://github.com/o/p/issues/4#issuecomment-2\",\"user\":{\"login\":\"m\"},\"body\":\"hi\"}]"
  assert github.parse_comments(body)
    == Ok([
      github.Comment(3, Some(12), "m", "/gantry check"),
      github.Comment(2, None, "m", "hi"),
    ])
}

pub fn write_maintain_and_admin_count_as_writers_test() {
  let of = fn(level) {
    github.parse_authority("{\"permission\":\"" <> level <> "\"}")
  }
  assert of("admin") == Ok(ci.Writer)
  assert of("write") == Ok(ci.Writer)
  assert of("read") == Ok(ci.Reader)
  assert of("none") == Ok(ci.Reader)
  assert github.parse_authority("{}") == Error(Nil)
}
