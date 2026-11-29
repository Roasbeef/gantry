%% Tar metadata and archive writing through erl_tar for the Gleam worker,
%% and in-memory extraction for the controller's suite planner.
-module(gantry_worker_ffi).
-export([entries/1, archive_open/1, archive_add/3, archive_add_tree/3,
         archive_close/1, remove_directory/1, regular_files/1]).

entries(Path) ->
    try erl_tar:table(unicode:characters_to_list(Path), [verbose]) of
        {ok, Headers} -> members(Headers, []);
        {error, _} -> {error, <<"invalid Git source archive">>}
    catch
        error:_ -> {error, <<"invalid Git source archive">>}
    end.

members([], Acc) -> {ok, lists:reverse(Acc)};
members([{Path, Type, _, _, _, _, _} | Rest], Acc)
  when Type =:= directory; Type =:= regular; Type =:= symlink ->
    case unicode:characters_to_binary(Path) of
        Name when is_binary(Name) -> members(Rest, [{Type, Name} | Acc]);
        _ -> {error, <<"invalid path in source archive">>}
    end;
members(_, _) -> {error, <<"unsupported entry in source archive">>}.

%% Read every regular file of an archive into memory. erl_tar resolves the
%% pax headers Git writes for long names, which a hand-written reader would
%% have to reimplement.
regular_files(Path) ->
    try erl_tar:extract(unicode:characters_to_list(Path), [memory]) of
        {ok, Files} -> named(Files, []);
        {error, _} -> {error, <<"invalid Git planning archive">>}
    catch
        error:_ -> {error, <<"invalid Git planning archive">>}
    end.

named([], Acc) -> {ok, lists:reverse(Acc)};
named([{Path, Bytes} | Rest], Acc) ->
    case unicode:characters_to_binary(Path) of
        Name when is_binary(Name) -> named(Rest, [{Name, Bytes} | Acc]);
        _ -> {error, <<"invalid path in planning archive">>}
    end.

archive_open(Path) ->
    case erl_tar:open(unicode:characters_to_list(Path), [write]) of
        {ok, Archive} -> {ok, Archive};
        {error, _} -> {error, <<"cannot open dependency archive">>}
    end.

archive_add(Archive, Path, Bytes) ->
    Name = unicode:characters_to_list(Path),
    archive_result(erl_tar:add(Archive, Bytes, Name, [{mode, 8#644}, {mtime, 0}])).

archive_add_tree(Archive, Directory, Name) ->
    archive_result(erl_tar:add(Archive, unicode:characters_to_list(Directory),
                               unicode:characters_to_list(Name),
                               [{mtime, 0}, {atime, 0}, {ctime, 0}, {uid, 0}, {gid, 0}])).

archive_close(Archive) -> archive_result(erl_tar:close(Archive)).

archive_result(ok) -> {ok, nil};
archive_result({error, _}) -> {error, <<"cannot write dependency archive">>}.

%% Remove one empty directory with rmdir(2). A cgroup v2 directory can only
%% be removed this way: its interface files cannot be unlinked, so a
%% recursive delete fails on the first of them. A missing directory is
%% already removed.
remove_directory(Path) ->
    case file:del_dir(unicode:characters_to_list(Path)) of
        ok -> {ok, nil};
        {error, enoent} -> {ok, nil};
        {error, Reason} ->
            {error, unicode:characters_to_binary(atom_to_list(Reason))}
    end.
