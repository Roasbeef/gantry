%% Parse YAML with yamerl, the maintained Erlang YAML 1.2 parser, and hand
%% Gleam a plain tree. Anchors and aliases are refused before construction:
%% yamerl can resolve an alias to the wrong node, and a generated build file
%% never uses them. Detailed constructors keep a map's keys in order,
%% repeats included, and tell an empty map from an empty sequence, so the
%% Gleam side can refuse what the build schema cannot hold. An alias shares
%% its target in memory, so a document of nested aliases is small to hold
%% but exponential to walk; the walk stops after a fixed number of nodes.
-module(gantry_yaml_ffi).
-export([parse/1]).

-include_lib("yamerl/include/yamerl_nodes.hrl").
-include_lib("yamerl/include/yamerl_errors.hrl").
-include_lib("yamerl/include/yamerl_tokens.hrl").

-define(BUDGET, 100000).

parse(Text) ->
    case aliased(Text) of
        true -> {error, <<"anchors and aliases are not allowed">>};
        false -> construct(Text)
    end.

%% Whether the token stream holds an anchor or an alias.
aliased(Text) ->
    Watch = fun
        (#yamerl_anchor{}) -> throw(aliased);
        (#yamerl_alias{}) -> throw(aliased);
        (_) -> ok
    end,
    try yamerl_parser:string(Text, [{token_fun, Watch}]) of
        _ -> false
    catch
        throw:aliased -> true;
        _:_ -> false
    end.

construct(Text) ->
    try yamerl_constr:string(Text, [{detailed_constr, true}, {keep_duplicate_keys, true}]) of
        Docs ->
            try
                {Nodes, _} = lists:mapfoldl(fun(#yamerl_doc{root = Root}, Left) ->
                                                    node(Root, Left)
                                            end, ?BUDGET, Docs),
                {ok, Nodes}
            catch
                throw:budget -> {error, <<"the document expands to too many nodes">>}
            end
    catch
        throw:#yamerl_exception{errors = [First | _]} -> {error, describe(First)};
        _:_ -> {error, <<"the document does not parse">>}
    end.

node(_, 0) -> throw(budget);
node(#yamerl_null{}, Left) -> {null, Left - 1};
node(#yamerl_str{text = Text}, Left) -> {{text, unicode:characters_to_binary(Text)}, Left - 1};
node(#yamerl_bool{value = Value}, Left) -> {{flag, Value}, Left - 1};
node(#yamerl_int{value = Value}, Left) -> {{whole, Value}, Left - 1};
node(#yamerl_float{}, Left) -> {fraction, Left - 1};
node(#yamerl_seq{entries = Entries}, Left) ->
    {Nodes, Rest} = lists:mapfoldl(fun node/2, Left - 1, Entries),
    {{sequence, Nodes}, Rest};
node(#yamerl_map{pairs = Pairs}, Left) ->
    {Nodes, Rest} = lists:mapfoldl(fun({Key, Value}, Budget) ->
                                           {K, B1} = node(Key, Budget),
                                           {V, B2} = node(Value, B1),
                                           {{K, V}, B2}
                                   end, Left - 1, Pairs),
    {{mapping, Nodes}, Rest};
node(_, Left) -> {other, Left - 1}.

describe(#yamerl_parsing_error{text = Text, line = Line, column = Column})
  when is_list(Text), is_integer(Line), is_integer(Column) ->
    unicode:characters_to_binary(io_lib:format("~ts at line ~b, column ~b", [Text, Line, Column]));
describe(#yamerl_parsing_error{text = Text}) when is_list(Text) ->
    unicode:characters_to_binary(Text);
describe(_) ->
    <<"the document does not parse">>.
