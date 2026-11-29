//// yamerl, the maintained Erlang YAML parser, has no maintained Gleam
//// binding that packages cleanly into a release, so this bridge calls it
//// and returns a plain tree. The conversion to the build schema and every
//// refusal stay in Gleam (`gantry/manifest`).

/// One YAML node. `Other` is any tagged kind the build schema has no place
/// for, such as a timestamp or a binary.
pub type Node {
  Null
  Text(String)
  Flag(Bool)
  Whole(Int)
  Fraction
  Sequence(List(Node))
  Mapping(List(#(Node, Node)))
  Other
}

/// Parse every document in a YAML text, or say why it does not parse.
///
/// ## Examples
///
/// ```gleam
/// // ffi_yaml.parse("a: 1\n") == Ok([Mapping([#(Text("a"), Whole(1))])])
/// ```
@external(erlang, "gantry_yaml_ffi", "parse")
pub fn parse(text: String) -> Result(List(Node), String)
