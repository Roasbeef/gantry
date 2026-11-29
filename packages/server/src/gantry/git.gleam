//// One persistent bare mirror per repository holds every Git object the
//// controller reads, so each request fetches only what is new. A candidate
//// bundle is published atomically into shared storage before the queue sees
//// its OID.
////
//// ## Flow
////
//// `session` takes the repository's lock, creates the mirror on first use
//// with `open`, and runs the caller's work against it. `fetch` resolves a
//// ref or object to a commit, `command` and `ancestor` read it, and
//// `preserve` publishes a candidate bundle. `listing` lists a revision's
//// files with their blob IDs and `contents` reads the few a suite planner
//// needs, through a `Runner` over the mirror or, for the CLI, a checkout. The lock is a node-local OTP
//// global lock keyed by repository name. It serializes the shared state
//// that concurrent Git processes would corrupt: `FETCH_HEAD`, the
//// `refs/heads/candidate` name, the attributes file and the archive scratch
//// files. A lock held by a crashed process is released by OTP, so no stale
//// lock needs cleanup. Different repositories never contend.
////
//// | State | Where | Lifetime |
//// | --- | --- | --- |
//// | Mirror | `<data>/mirrors/<owner>/<name>.git` | Persists. Deleting it is safe, and the next request refetches. |
//// | Tracking refs | `refs/gantry/...` in the mirror | Persist, so a fetch advertises what it already has. |
//// | Scratch files | Beside the mirror, random names | Deleted by the call that made them. |
////
//// `preserve` writes a candidate bundle under a random name in shared
//// storage, flushes it with `sync`, and renames it into place.

import envoy
import gantry/blobs
import gantry/config
import gantry/fault.{type Fault}
import gantry/internal/ffi_host
import gantry/internal/ffi_lock
import gantry/internal/ffi_worker
import gantry_core/chunks
import gleam/bit_array
import gleam/bool
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import simplifile

/// The repository's persistent bare mirror and its configured remote.
pub type Session {
  Session(dir: String, url: String, env: List(#(String, String)))
}

/// Run one controller operation against the repository's mirror while
/// holding its lock. The mirror survives the call, and the work must delete
/// any scratch file it makes.
///
/// ## Examples
///
/// ```gleam
/// // git.session(cfg, repo, fn(s) { git.fetch(s, "refs/heads/main") })
/// ```
pub fn session(
  cfg: config.Config,
  repo: config.Repository,
  work: fn(Session) -> Result(a, Fault),
) -> Result(a, Fault) {
  // Send credentials only to the configured GitHub HTTPS endpoint. Git's
  // housekeeping must finish inside the call that triggers it, or it would
  // run after the lock is released.
  let #(url, configuration) = case repo.provider {
    config.Local(path) -> #(path, [#("gc.autoDetach", "false")])
    config.GitHub(_) -> {
      let auth =
        bit_array.base64_encode(
          <<"x-access-token:":utf8, cfg.github_token:utf8>>,
          True,
        )
      #("https://github.com/" <> repo.name <> ".git", [
        #("gc.autoDetach", "false"),
        #(
          "http.https://github.com/.extraHeader",
          "Authorization: Basic " <> auth,
        ),
      ])
    }
  }

  let s = Session(mirror(cfg, repo), url, environment(configuration))

  ffi_lock.with_lock(repo.name, fn() {
    use Nil <- result.try(open(s))
    work(s)
  })
}

/// Pass Git its configuration through the environment, so no credential
/// reaches a file or a command line.
fn environment(
  configuration: List(#(String, String)),
) -> List(#(String, String)) {
  let entries =
    list.index_map(configuration, fn(pair, index) {
      let n = int.to_string(index)
      [#("GIT_CONFIG_KEY_" <> n, pair.0), #("GIT_CONFIG_VALUE_" <> n, pair.1)]
    })
  list.flatten([
    [#("GIT_CONFIG_COUNT", int.to_string(list.length(configuration)))],
    list.flatten(entries),
    [
      #("GIT_TERMINAL_PROMPT", "0"),
      #("GIT_CONFIG_NOSYSTEM", "1"),
      #("GIT_CONFIG_GLOBAL", "/dev/null"),
      #("GIT_AUTHOR_NAME", "Gantry"),
      #("GIT_AUTHOR_EMAIL", "gantry@localhost"),
      #("GIT_COMMITTER_NAME", "Gantry"),
      #("GIT_COMMITTER_EMAIL", "gantry@localhost"),
    ],
  ])
}

/// Locate a repository's mirror. The name is a validated `owner/name` slug.
fn mirror(cfg: config.Config, repo: config.Repository) -> String {
  cfg.data <> "/mirrors/" <> repo.name <> ".git"
}

/// Create the bare mirror on first use. `HEAD` exists only after Git has
/// finished initializing, so a crash midway leaves a directory that the
/// next call initializes again.
fn open(s: Session) -> Result(Nil, Fault) {
  // A finished initialization is the only state worth reusing.
  case simplifile.is_file(s.dir <> "/HEAD") {
    Ok(True) -> Ok(Nil)
    Ok(False) | Error(_) -> {
      use Nil <- result.try(
        simplifile.create_directory_all(s.dir)
        |> result.replace_error(fault.Unavailable(
          "cannot create the Git mirror directory",
        )),
      )
      command(s, ["init", "--bare", "--quiet", "--template="])
      |> result.replace(Nil)
    }
  }
}

/// A fresh random path for a scratch file beside the mirror. The caller
/// deletes it before the session ends.
///
/// ## Examples
///
/// ```gleam
/// // git.scratch(s, "source.tar")
/// // -> "/data/mirrors/o/p.git/gantry-4f9c1a2b7d3e5a60-source.tar"
/// ```
pub fn scratch(s: Session, name: String) -> String {
  s.dir <> "/gantry-" <> blobs.unique_suffix() <> "-" <> name
}

/// Preserve Git exit codes for commands with meaningful negative answers.
///
/// ## Examples
///
/// ```gleam
/// // git.raw(s, ["merge-base", "--is-ancestor", base, head])
/// // -> Ok(#(1, ""))
/// ```
pub fn raw(s: Session, args: List(String)) -> Result(#(Int, String), Fault) {
  case ffi_host.run("git", list.append(["-C", s.dir], args), s.env, 120_000) {
    Ok(reply) -> Ok(reply)

    // The runner kills only the Git process it started when its deadline
    // passes, and a killed Git cannot remove the lock files it created.
    // This session holds the repository's lock, so no other Git of ours is
    // using the mirror, and a lock file left behind is stale. Without this a
    // single timeout would fail every later fetch with "File exists".
    Error(reason) -> {
      clear_locks(s.dir)
      Error(fault.Unavailable(reason))
    }
  }
}

/// Delete the `.lock` files a killed Git leaves in a mirror. Callers hold the
/// repository's session lock, so every lock file found is stale.
///
/// ## Examples
///
/// ```gleam
/// // git.clear_locks("/data/mirrors/owner/project.git")
/// ```
pub fn clear_locks(directory: String) -> Nil {
  // An unreadable directory has nothing to clear.
  case simplifile.get_files(directory) {
    Ok(files) ->
      list.each(files, fn(path) {
        // Only lock files are removed.
        case string.ends_with(path, ".lock") {
          True -> {
            let _ = simplifile.delete_file(path)
            Nil
          }
          False -> Nil
        }
      })
    Error(_) -> Nil
  }
}

/// Execute Git with structured arguments.
///
/// ## Examples
///
/// ```gleam
/// // git.command(s, ["version"])
/// ```
pub fn command(s: Session, args: List(String)) -> Result(String, Fault) {
  use #(status, out) <- result.try(raw(s, args))

  // A nonzero exit carries Git’s bounded diagnostic.
  case status {
    0 -> Ok(out)
    _ -> Error(fault.Unavailable("Git operation failed: " <> string.trim(out)))
  }
}

/// Fetch an exact object or ref and return its resolved commit. A ref keeps
/// a tracking ref in the mirror, so the next fetch advertises what the
/// mirror already has and transfers only the difference. A full object ID
/// that the mirror already holds needs no fetch.
///
/// ## Examples
///
/// ```gleam
/// // git.fetch(s, "refs/heads/main")
/// ```
pub fn fetch(s: Session, reference: String) -> Result(String, Fault) {
  // A ref moves, so it is tracked and refetched. An object ID is fixed.
  case string.starts_with(reference, "refs/") {
    True -> {
      let tracking = "refs/gantry/" <> string.drop_start(reference, 5)
      use _ <- result.try(
        command(s, [
          "fetch",
          "--quiet",
          "--no-tags",
          "--",
          s.url,
          "+" <> reference <> ":" <> tracking,
        ]),
      )
      oid(s, tracking)
    }
    False -> {
      use #(known, _) <- result.try(
        raw(s, ["cat-file", "-e", reference <> "^{commit}"]),
      )

      // An object ID is content-addressed, so a local copy is the object.
      case known {
        0 -> oid(s, reference)
        _ -> {
          use _ <- result.try(
            command(s, [
              "fetch",
              "--quiet",
              "--no-tags",
              "--",
              s.url,
              reference,
            ]),
          )
          oid(s, "FETCH_HEAD")
        }
      }
    }
  }
}

/// The result of merging two commits without a work tree.
pub type Merge {
  /// A clean merge, and the tree object that holds it.
  Merged(tree: String)

  /// The commits conflict. The text is Git's conflict report.
  Conflicted(detail: String)
}

/// Merge two commits into a new tree object. Git reserves exit code one for
/// a conflict, so a conflict is an answer and any other failure is an error.
///
/// ## Examples
///
/// ```gleam
/// // git.merge_tree(s, base, head)
/// ```
pub fn merge_tree(
  s: Session,
  parent: String,
  head: String,
) -> Result(Merge, Fault) {
  use #(status, out) <- result.try(
    raw(s, ["merge-tree", "--write-tree", parent, head]),
  )

  // The first line of a clean merge is the tree.
  case status {
    0 -> Ok(Merged(string.trim(out)))
    1 -> Ok(Conflicted(string.trim(out)))
    _ -> Error(fault.Unavailable("Git operation failed: " <> string.trim(out)))
  }
}

/// Resolve an object as a full commit identity.
///
/// ## Examples
///
/// ```gleam
/// // git.oid(s, "FETCH_HEAD")
/// ```
pub fn oid(s: Session, reference: String) -> Result(String, Fault) {
  use out <- result.try(
    command(s, ["rev-parse", "--verify", reference <> "^{commit}"]),
  )
  let value = string.trim(out)

  // Only full immutable commit identifiers cross into the queue.
  case string.byte_size(value) == 40 && blobs.lower_hex(value) {
    True -> Ok(value)
    False -> Error(fault.Internal("Git returned an invalid commit OID"))
  }
}

/// Distinguish a negative ancestry result from an unreadable object graph.
///
/// ## Examples
///
/// ```gleam
/// // git.ancestor(s, base, candidate)
/// ```
pub fn ancestor(
  s: Session,
  older: String,
  newer: String,
) -> Result(Bool, Fault) {
  use #(status, _) <- result.try(
    raw(s, ["merge-base", "--is-ancestor", older, newer]),
  )

  // Git reserves exit code one for a valid negative ancestry answer.
  case status {
    0 -> Ok(True)
    1 -> Ok(False)
    _ -> Error(fault.Unavailable("unable to check Git ancestry"))
  }
}

/// Locate the immutable bundle on shared controller storage.
///
/// ## Examples
///
/// ```gleam
/// // git.bundle(cfg, repo, candidate)
/// ```
pub fn bundle(
  cfg: config.Config,
  repo: config.Repository,
  commit: String,
) -> String {
  cfg.blobs <> "/git/" <> repo.name <> "/" <> commit <> ".bundle"
}

/// Publish the integration objects missing from the protected target history.
///
/// ## Examples
///
/// ```gleam
/// // git.preserve(cfg, repo, s, base, candidate)
/// ```
pub fn preserve(
  cfg: config.Config,
  repo: config.Repository,
  s: Session,
  base: String,
  commit: String,
) -> Result(Nil, Fault) {
  let dir = cfg.blobs <> "/git/" <> repo.name
  use Nil <- result.try(
    simplifile.create_directory_all(dir)
    |> result.replace_error(fault.Unavailable(
      "cannot create shared Git directory",
    )),
  )
  use _ <- result.try(
    command(s, ["update-ref", "refs/heads/candidate", commit]),
  )

  // Git writes to a lockfile and renames on success. A per-operation name
  // avoids contention until the complete file is ready to publish, and it
  // shares the destination filesystem so the final rename is atomic.
  let tmp = dir <> "/.bundle-" <> blobs.unique_suffix()
  let outcome = {
    use _ <- result.try(
      command(s, ["bundle", "create", tmp, "refs/heads/candidate", "^" <> base]),
    )
    use Nil <- result.try(sync(tmp))

    use Nil <- result.try(
      simplifile.rename(tmp, bundle(cfg, repo, commit))
      |> result.replace_error(fault.Unavailable(
        "cannot publish candidate bundle",
      )),
    )
    sync(dir)
  }
  let _ = simplifile.delete_file(tmp)
  outcome
}

/// Flush a published path, treating a failure as a retryable storage fault.
fn sync(path: String) -> Result(Nil, Fault) {
  ffi_host.sync_path(path) |> result.map_error(fault.Unavailable)
}

/// Build a tar of a shallow `.git` for one commit: the commit with its
/// parents cut off, its trees and blobs, a detached `HEAD` and an index that
/// matches the commit's tree. Extracted over a checkout of the same commit,
/// it makes `git status` clean and `git rev-parse HEAD` answer.
///
/// The repository is assembled in a scratch directory beside the mirror. The
/// pack comes from `git fetch --depth 1` out of the mirror, which names the
/// commit in `shallow` itself. No remote is configured, so nothing in the
/// archive could fetch.
///
/// ## Examples
///
/// ```gleam
/// // git.shallow_metadata(s, commit)
/// ```
pub fn shallow_metadata(s: Session, commit: String) -> Result(BitArray, Fault) {
  // A full object ID is the only name that cannot be read as an option.
  use Nil <- result.try(case string.byte_size(commit) == 40 {
    True -> Ok(Nil)
    False -> Error(fault.Internal("metadata needs a full commit ID"))
  })

  use here <- result.try(
    simplifile.current_directory()
    |> result.replace_error(fault.Unavailable("cannot resolve mirror path")),
  )

  // Git runs from the scratch repository, so the mirror path must not be
  // relative to the mirror's own directory.
  let mirror = case string.starts_with(s.dir, "/") {
    True -> s.dir
    False -> here <> "/" <> s.dir
  }

  let work = scratch(s, "metadata")
  let repo = work <> "/repo"
  let tar = work <> ".tar"

  let built = {
    use Nil <- result.try(
      simplifile.create_directory_all(repo)
      |> result.replace_error(fault.Unavailable("cannot create metadata dir")),
    )
    let env = s.env
    let in_repo = fn(args) {
      // Only a zero exit is a step done, and the message carries Git's text.
      case ffi_host.run("git", ["-C", repo, ..args], env, 120_000) {
        Ok(#(0, out)) -> Ok(out)
        Ok(#(_, out)) ->
          Error(fault.Unavailable(
            "Git metadata step failed: " <> string.trim(out),
          ))
        Error(reason) -> Error(fault.Unavailable(reason))
      }
    }
    use _ <- result.try(in_repo(["init", "--quiet", "--template="]))

    // The commit is named by object ID, which a protocol v2 upload-pack
    // serves whether or not a ref points at it. That is how an integration
    // commit that no ref names yet can be read from the mirror.
    use _ <- result.try(
      in_repo([
        "fetch",
        "--quiet",
        "--no-tags",
        "--depth=1",
        "--",
        mirror,
        commit,
      ]),
    )
    use _ <- result.try(in_repo(["update-ref", "--no-deref", "HEAD", commit]))
    use _ <- result.try(in_repo(["read-tree", commit]))

    // Drop what only describes this fetch.
    let _ = simplifile.delete(repo <> "/.git/FETCH_HEAD")
    let _ = simplifile.delete(repo <> "/.git/logs")

    use archive <- result.try(
      ffi_worker.archive_open(tar)
      |> result.map_error(fault.Unavailable),
    )
    let added =
      ffi_worker.archive_add_tree(archive, repo <> "/.git", ".git")
      |> result.map_error(fault.Unavailable)
    let closed =
      ffi_worker.archive_close(archive) |> result.map_error(fault.Unavailable)
    use Nil <- result.try(added)
    use Nil <- result.try(closed)
    simplifile.read_bits(tar)
    |> result.replace_error(fault.Unavailable("cannot read metadata archive"))
  }
  let _ = simplifile.delete(work)
  let _ = simplifile.delete(tar)
  built
}

/// The most bytes a revision's file listing may take. Git writes about 60
/// bytes per file, so the bound admits about a million files.
pub const listing_limit = 67_108_864

/// Run Git with structured arguments and return at most `limit` bytes of
/// its standard output, or a fault for a failed, clipped, or late command.
pub type Runner =
  fn(List(String), Int) -> Result(BitArray, Fault)

/// One entry a revision tracks: its path, its mode (which `git archive`
/// carries as the executable bit or a symlink, and `040000` for a
/// directory), and its blob or tree ID. Git's ID of a directory is a digest
/// of everything below it, which is what lets an input be keyed by one ID.
pub type Entry {
  Entry(path: String, mode: String, oid: String)
}

/// A runner over this session's mirror.
///
/// ## Examples
///
/// ```gleam
/// // git.listing(git.mirror_runner(s), commit)
/// ```
pub fn mirror_runner(s: Session) -> Runner {
  let dir = s.dir
  let env = s.env
  fn(args, limit) {
    let reply = capture(["-C", dir, ..args], env, limit)

    // A timeout can leave lock files that would fail every later call.
    case reply {
      Error(fault.Unavailable("Git did not return" <> _)) -> clear_locks(dir)
      Ok(_) | Error(_) -> Nil
    }

    reply
  }
}

/// A runner over a working checkout, for the CLI. It inherits the user's
/// Git configuration and environment.
///
/// ## Examples
///
/// ```gleam
/// // git.listing(git.checkout_runner("."), "HEAD")
/// ```
pub fn checkout_runner(directory: String) -> Runner {
  fn(args, limit) { capture(["-C", directory, ..args], [], limit) }
}

/// Every file and directory a revision tracks, with the root as `"."`.
/// Submodule entries are left out, since `git archive` stages nothing for
/// them.
///
/// ## Examples
///
/// ```gleam
/// // git.listing(run, commit)
/// // -> Ok([Entry(".", "040000", "…"), Entry("go.mod", "100644", "…")])
/// ```
pub fn listing(run: Runner, revision: String) -> Result(List(Entry), Fault) {
  use root <- result.try(run(
    ["rev-parse", "--verify", revision <> "^{tree}"],
    4096,
  ))
  use root <- result.try(
    bit_array.to_string(root)
    |> result.replace_error(fault.Unavailable("unreadable tree ID")),
  )
  use bytes <- result.try(run(
    ["ls-tree", "-r", "-t", "-z", "--full-tree", revision <> "^{tree}"],
    listing_limit,
  ))
  use text <- result.try(
    bit_array.to_string(bytes)
    |> result.replace_error(fault.Invalid(
      "revision has a path that is not UTF-8",
    )),
  )
  string.split(text, "\u{0000}")
  |> list.filter_map(fn(record) {
    use #(meta, path) <- result.try(string.split_once(record, "\t"))

    // Each record is `<mode> <type> <oid>`. A commit is a submodule.
    case string.split(meta, " ") {
      [mode, "blob", oid] | [mode, "tree", oid] -> Ok(Entry(path, mode, oid))
      _ -> Error(Nil)
    }
  })
  |> list.prepend(Entry(".", directory, string.trim(root)))
  |> Ok
}

/// The attributes every projection of a revision uses. Git gives
/// `info/attributes` the highest priority, so these fix export and checkout
/// conversions and a repository's own `.gitattributes` cannot omit or
/// rewrite an input.
pub const raw_projection =
  "* -export-ignore -export-subst -text -crlf !eol -ident !filter !working-tree-encoding\n"

/// The mode Git gives a directory.
pub const directory = "040000"

/// Read the text of the named files at a revision with one `git archive`.
/// A file that is not UTF-8 is left out, which a planner treats as a file
/// it cannot read.
///
/// ## Examples
///
/// ```gleam
/// // git.contents(run, commit, ["go.mod"])
/// // -> Ok([#("go.mod", "module m\n")])
/// ```
pub fn contents(
  run: Runner,
  revision: String,
  paths: List(String),
) -> Result(List(#(String, String)), Fault) {
  use <- bool.guard(paths == [], Ok([]))
  use common <- result.try(run(
    ["rev-parse", "--path-format=absolute", "--git-common-dir"],
    4096,
  ))
  use common <- result.try(
    bit_array.to_string(common)
    |> result.replace_error(fault.Unavailable("unreadable Git directory")),
  )
  let tmp = envoy.get("TMPDIR") |> result.unwrap("/tmp")
  let view = tmp <> "/gantry-plan-" <> blobs.unique_suffix() <> ".git"

  // A repository's own attributes can drop paths from `git archive` or
  // rewrite them. The planner reads through a throwaway bare repository
  // that borrows the objects and fixes the attributes, so a planned file is
  // read exactly as the archive that stages it, in a mirror or a checkout.
  let read = {
    use _ <- result.try(run(
      ["init", "--bare", "--quiet", "--template=", view],
      4096,
    ))
    use Nil <- result.try(
      simplifile.write(
        string.trim(common) <> "/objects\n",
        to: view <> "/objects/info/alternates",
      )
      |> result.try(fn(_) { simplifile.create_directory_all(view <> "/info") })
      |> result.try(fn(_) {
        simplifile.write(raw_projection, to: view <> "/info/attributes")
      })
      |> result.replace_error(fault.Unavailable("cannot prepare planning view")),
    )

    // Literal pathspecs keep a file name such as `a*b` from matching others.
    run(
      list.append(
        [
          "--git-dir=" <> view,
          "--literal-pathspecs",
          "archive",
          "--format=tar",
          revision <> "^{tree}",
          "--",
        ],
        paths,
      ),
      chunks.input_limit,
    )
  }
  let _ = simplifile.delete(view)
  use bytes <- result.try(read)
  use members <- result.map(
    ffi_worker.regular_files(bytes) |> result.map_error(fault.Unavailable),
  )
  list.filter_map(members, fn(member) {
    let #(name, bytes) = member
    bit_array.to_string(bytes) |> result.map(fn(text) { #(name, text) })
  })
}

/// Run Git and keep its standard output as bytes, up to `limit`. Output
/// past the limit is a refusal, since a clipped listing would plan from a
/// partial tree.
fn capture(
  args: List(String),
  env: List(#(String, String)),
  limit: Int,
) -> Result(BitArray, Fault) {
  use reply <- result.try(
    ffi_host.capture(
      "git",
      args,
      ffi_host.Inherit(env),
      ffi_host.Stdout,
      limit + 1,
      120_000,
    )
    |> result.map_error(fault.Unavailable),
  )

  // Only a complete capture of a zero exit is the whole answer.
  case reply.exit, reply.capture {
    ffi_host.Exited(0), ffi_host.Complete -> Ok(reply.bytes)
    ffi_host.Exited(0), ffi_host.Clipped ->
      Error(fault.Invalid("Git output exceeds the planning limit"))
    ffi_host.Exited(_), _ -> Error(fault.Unavailable("Git operation failed"))
    ffi_host.TimedOut, _ ->
      Error(fault.Unavailable("Git did not return after its wall deadline"))
  }
}
