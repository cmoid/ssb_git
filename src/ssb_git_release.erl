%% SPDX-License-Identifier: GPL-2.0-only
%%
%% Copyright (C) 2026 Commonwealth of Scuttlebutt
%%
%% `git ssb release ...`: publish, extend, withdraw, list and download the
%% releases ssb_git_releases indexes.
%%
%%   git ssb release <tag> [--title T] [--notes FILE] [--platform P] FILE...
%%   git ssb release add <release-id|tag> [--platform P] FILE...
%%   git ssb release withdraw <release-id|tag> [--reason TEXT]
%%   git ssb release reinstate <release-id|tag>
%%   git ssb release list [<repo>] [--all]       <repo>: ssb://%id, %id or a remote
%%   git ssb release show <release-id|tag> [--print id|notes|reason|assets|json]
%%   git ssb release download <repo> [<tag>] [--platform P | --name N | --all]
%%                                           [--dir D] [--force]
%%
%% The publishing commands work on the repo `--remote` (default origin)
%% points at, and only for its author: nobody else's release would count.
%%
%% Publishing runs in a push's order — blobs first, message last — and
%% every check that could refuse runs before the first blob is stored.  An
%% interrupted release leaves unreferenced blobs, which blob GC collects;
%% it never leaves a message naming blobs that were never stored.
-module(ssb_git_release).

-export([main/1]).

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").
-endif.

-define(VALUE_FLAGS, ["--title", "--notes", "--reason", "--platform", "--remote",
                      "--name", "--dir", "--print"]).
-define(BOOL_FLAGS, ["--all", "--force"]).

main(Args) ->
    try
        case parse(Args) of
            {ok, Pos, Flags} -> run(Pos, Flags);
            {error, Why}     -> fail("~s", [Why])
        end
    catch
        throw:{release_failed, Text} ->
            io:format(standard_error, "git ssb release: ~ts~n", [Text]),
            1;
        throw:{push_failed, Text} ->
            io:format(standard_error, "git ssb release: ~ts~n", [Text]),
            1;
        throw:usage ->
            usage(),
            2
    end.

fail(Fmt, Args) ->
    throw({release_failed, lists:flatten(io_lib:format(Fmt, Args))}).

run(["add", Ref | Files], F) when Files =/= [] -> cmd_add(Ref, Files, F);
run(["withdraw", Ref], F)                      -> cmd_edit(Ref, true, F);
run(["reinstate", Ref], F)                     -> cmd_edit(Ref, false, F);
run(["show", Ref], F)                          -> cmd_show(Ref, F);
run(["list"], F)                               -> cmd_list(none, F);
run(["list", Repo], F)                         -> cmd_list(Repo, F);
run(["download", Repo], F)                     -> cmd_download(Repo, none, F);
run(["download", Repo, Tag], F)                -> cmd_download(Repo, Tag, F);
run([Cmd | _], _) when Cmd =:= "add"; Cmd =:= "withdraw"; Cmd =:= "reinstate";
                       Cmd =:= "list"; Cmd =:= "download"; Cmd =:= "show" ->
    throw(usage);
run(["help"], _)                               -> usage(), 0;
run([Tag | Files], F)                          -> cmd_release(Tag, Files, F);
run([], _)                                     -> throw(usage).

%% {ok, Positional, #{Flag => Value | true}} | {error, Text}
parse(Args) ->
    parse(Args, [], #{}).

parse([], Pos, Flags) ->
    {ok, lists:reverse(Pos), Flags};
parse([F, V | Rest], Pos, Flags) when F =:= "--title"; F =:= "--notes"; F =:= "--reason";
                                      F =:= "--platform"; F =:= "--remote";
                                      F =:= "--name"; F =:= "--dir"; F =:= "--print" ->
    parse(Rest, Pos, Flags#{F => V});
parse([F | Rest], Pos, Flags) when F =:= "--all"; F =:= "--force" ->
    parse(Rest, Pos, Flags#{F => true});
parse(["--" ++ _ = F | _], _, _) ->
    case lists:member(F, ?VALUE_FLAGS) of
        true  -> {error, io_lib:format("~s needs a value", [F])};
        false -> {error, io_lib:format("unknown option ~s", [F])}
    end;
parse([P | Rest], Pos, Flags) ->
    parse(Rest, [P | Pos], Flags).

%%%===================================================================
%%% git ssb release <tag> FILE...
%%%===================================================================

cmd_release(Tag0, Files, F) ->
    Tag = tag_name(Tag0),
    Ref = <<"refs/tags/", Tag/binary>>,
    {Peer, Repo} = my_repo(F),
    Published = case [H || #{~"name" := N, ~"hash" := H}
                               <- maps:get(~"refs", call(Peer, [~"git", ~"refs"],
                                                         [{[{~"repo", Repo}]}])),
                           N =:= Ref] of
                    [H | _] -> H;
                    []      -> fail("~s has not published tag ~s; push it first",
                                    [Repo, Tag])
                end,
    case ssb_git_local:git_quiet(["rev-parse", "--verify", "--quiet", Ref]) of
        {0, Out} ->
            case string:trim(Out) of
                Published -> ok;
                Local     -> fail("tag ~s is ~s here but ~s on ssb; push it first",
                                  [Tag, Local, Published])
            end;
        _ ->
            fail("no tag ~s in this repository", [Tag])
    end,
    case [X || {_, #{~"tag" := T, ~"id" := X}} <- releases(Peer, Repo), T =:= Tag] of
        []        -> ok;
        [Old | _] -> fail("tag ~s already has release ~s; use `git ssb release add`",
                          [Tag, Old])
    end,
    {TagSha, Commit} = pinned(Published),
    Update = publishing_update(Peer, Repo, Ref, Published),
    Text = notes(F),
    Prepared = prepare(Files, F),
    Assets = upload(Peer, Prepared),
    Content = {[{~"type", ~"git-release"}, {~"repo", Repo}, {~"tag", Tag}]
               ++ [{~"tag_sha1", TagSha} || TagSha =/= null]
               ++ [{~"commit_sha1", Commit}]
               ++ [{~"update", Update} || Update =/= null]
               ++ [{~"title", unicode:characters_to_binary(T)}
                   || T <- [maps:get("--title", F, "")], T =/= ""]
               ++ [{~"text", Text} || Text =/= null]
               ++ [{~"assets", Assets}]},
    Id = publish(Peer, Content),
    io:format("~s~n", [Id]),
    io:format(standard_error, "released ~s with ~b asset(s)~n", [Tag, length(Assets)]),
    0.

tag_name("refs/tags/" ++ T) -> unicode:characters_to_binary(T);
tag_name(T)                 -> unicode:characters_to_binary(T).

%% {TagSha1 | null, CommitSha1} for the published value of a tag: an
%% annotated tag is its own object, a lightweight tag the commit itself.
pinned(Value) ->
    Type = case ssb_git_local:git_quiet(["cat-file", "-t", Value]) of
               {0, T} -> string:trim(T);
               _      -> fail("~s is not in this repository", [Value])
           end,
    case ssb_git_local:git_quiet(["rev-parse", "--verify", "--quiet",
                                  <<Value/binary, "^{commit}">>]) of
        {0, C} ->
            Commit = string:trim(C),
            case Type of
                ~"tag" -> {Value, Commit};
                _      -> {null, Commit}
            end;
        _ ->
            fail("tag ~s does not point at a commit", [Value])
    end.

%% The oldest update of the repo that set Ref to Value: the push that
%% published the tag.
publishing_update(Peer, Repo, Ref, Value) ->
    Updates = call(Peer, [~"git", ~"updates"], [{[{~"repo", Repo}]}]),
    case [K || #{~"key" := K, ~"refs" := Rs} <- Updates,
               lists:member([Ref, Value], Rs)] of
        []   -> null;
        Keys -> lists:last(Keys)
    end.

%%%===================================================================
%%% add / withdraw / reinstate
%%%===================================================================

cmd_add(RelRef, Files, F) ->
    {Peer, Repo} = my_repo(F),
    #{~"id" := Rel, ~"tag" := Tag} = R = my_release(Peer, Repo, RelRef),
    Prepared = prepare(Files, F),
    Current = [N || #{~"name" := N} <- maps:get(~"assets", R, [])],
    [io:format(standard_error, "~ts replaces the asset of that name~n", [N])
     || {N, _, _} <- Prepared, lists:member(N, Current)],
    Assets = upload(Peer, Prepared),
    Id = publish(Peer, {[{~"type", ~"git-release-asset"}, {~"release", Rel},
                         {~"assets", Assets}]}),
    io:format("~s~n", [Id]),
    io:format(standard_error, "added ~b asset(s) to ~s~n", [length(Assets), Tag]),
    0.

cmd_edit(RelRef, Withdraw, F) ->
    {Peer, Repo} = my_repo(F),
    #{~"id" := Rel, ~"tag" := Tag, ~"withdrawn" := Was} = my_release(Peer, Repo, RelRef),
    case Was =:= Withdraw of
        true  -> fail("~s is already ~s", [Tag, case Withdraw of
                                                     true  -> "withdrawn";
                                                     false -> "not withdrawn"
                                                 end]);
        false -> ok
    end,
    %% a reason only means something on a withdrawal; the notes are
    %% never touched
    Reason = case {Withdraw, maps:get("--reason", F, "")} of
                 {_, ""}    -> null;
                 {false, _} -> fail("--reason is for withdraw; reinstating clears it", []);
                 {true, Rs} -> unicode:characters_to_binary(Rs)
             end,
    Id = publish(Peer, {[{~"type", ~"git-release-edit"}, {~"release", Rel},
                         {~"withdrawn", Withdraw}]
                        ++ [{~"reason", Reason} || Reason =/= null]}),
    io:format("~s~n", [Id]),
    io:format(standard_error, "~s ~s~n",
              [case Withdraw of true -> "withdrew"; false -> "reinstated" end, Tag]),
    0.

%% A counted release of Repo, by message id or tag.
my_release(Peer, Repo, "%" ++ _ = Id0) ->
    Id = list_to_binary(Id0),
    case ssb_git_client:call(Peer, [~"git", ~"release"], [{[{~"id", Id}]}]) of
        {ok, #{~"repo" := Repo, ~"counted" := true} = R} -> R;
        {ok, #{~"repo" := Repo}} -> fail("~s is not the repo author's release", [Id]);
        {ok, #{}}                -> fail("~s is a release of another repo", [Id]);
        {error, Reason}          -> fail("~s: ~p", [Id, Reason])
    end;
my_release(Peer, Repo, Tag0) ->
    Tag = tag_name(Tag0),
    case [R || {_, #{~"tag" := T} = R} <- releases(Peer, Repo), T =:= Tag] of
        [R | _] -> R;
        []      -> fail("no release of ~s for tag ~s", [Repo, Tag])
    end.

%%%===================================================================
%%% show
%%%===================================================================

%% One release of the repo --remote points at, for people or for scripts
%% (erlbutt's scripts/release.sh mirrors releases with it):
%%   --print id      its message id
%%   --print notes   its current notes, as published or last edited
%%   --print reason  why it is withdrawn; nothing if it is not
%%   --print assets  "<name> <sha256>" per current asset
%%   --print json    every message that counts for it, as signed: a JSON
%%                   array of {"key", "value"}, the git-release first, then
%%                   its counted git-release-asset and git-release-edit
%%                   messages in feed order — each value byte for byte as
%%                   the node holds it, so the signatures can be checked
%%                   without a node (tools/verify-release)
cmd_show(Ref, F) ->
    Repo = remote_repo(maps:get("--remote", F, "origin")),
    {ok, Peer} = ssb_git_client:connect(),
    #{~"id" := Id} = R = find_release(Peer, Repo, Ref),
    case maps:get("--print", F, "") of
        "id" ->
            io:format("~s~n", [Id]);
        "notes" ->
            io:put_chars(maps:get(~"text", R, <<>>));
        "reason" ->
            case R of
                #{~"withdrawn" := true} ->
                    io:format("~ts~n", [maps:get(~"reason", R, ~"withdrawn")]);
                _ ->
                    ok
            end;
        "assets" ->
            [io:format("~ts ~s~n", [N, H])
             || #{~"name" := N, ~"sha256" := H} <- maps:get(~"assets", R, [])];
        "json" ->
            Msgs = [Id | counted_parts(Peer, Id)],
            io:put_chars(["[\n", lists:join(",\n", [signed(Peer, M) || M <- Msgs]), "\n]\n"]);
        "" ->
            print_release(R),
            case maps:get(~"text", R, null) of
                T when is_binary(T) -> io:format("~n~ts~n", [string:trim(T, trailing)]);
                _                   -> ok
            end;
        Other ->
            fail("--print takes id, notes, reason, assets or json, not ~s", [Other])
    end,
    0.

%% The ids of the asset and edit messages that count for release Id, in
%% feed order (the release's author's, so by sequence).
counted_parts(Peer, Id) ->
    #{} = R = call(Peer, [~"git", ~"release"], [{[{~"id", Id}]}]),
    Parts = [M || #{~"msg" := M, ~"counted" := true}
                      <- maps:get(~"all_assets", R, []) ++ maps:get(~"edits", R, []),
                  M =/= Id],
    Seq = [{seq(Peer, M), M} || M <- lists:usort(Parts)],
    [M || {_, M} <- lists:sort(Seq)].

seq(Peer, Id) ->
    case ssb_git_client:call(Peer, [~"get"], [Id]) of
        {ok, #{~"sequence" := S}} -> S;
        _                         -> fail("get ~s: not on this node", [Id])
    end.

%% {"key": Id, "value": <the value as the node holds it>}.
signed(Peer, Id) ->
    case ssb_git_client:call_raw(Peer, [~"get"], [Id]) of
        {ok, Value} -> [<<"{\"key\":\"">>, Id, <<"\",\"value\":">>, Value, <<"}">>];
        {error, R}  -> fail("get ~s: ~p", [Id, R])
    end.

%% A counted release of Repo by tag or id; unlike my_release/3, not
%% necessarily this feed's.
find_release(Peer, Repo, "%" ++ _ = Id0) ->
    Id = list_to_binary(Id0),
    case ssb_git_client:call(Peer, [~"git", ~"release"], [{[{~"id", Id}]}]) of
        {ok, #{~"repo" := Repo} = R} -> R;
        {ok, #{}}                    -> fail("~s is a release of another repo", [Id]);
        {error, Reason}              -> fail("~s: ~p", [Id, Reason])
    end;
find_release(Peer, Repo, Tag0) ->
    Tag = tag_name(Tag0),
    case [R || {_, #{~"tag" := T} = R} <- releases(Peer, Repo), T =:= Tag] of
        [R | _] -> R;
        []      -> fail("no release of ~s for tag ~s", [Repo, Tag])
    end.

%%%===================================================================
%%% list
%%%===================================================================

cmd_list(RepoArg, F) ->
    {ok, Peer} = ssb_git_client:connect(),
    Repo = case RepoArg of
               none -> remote_repo(maps:get("--remote", F, "origin"));
               _    -> repo_arg(RepoArg)
           end,
    Args = [{[{~"repo", Repo}] ++ [{~"all", true} || maps:is_key("--all", F)]}],
    Rs = call(Peer, [~"git", ~"releases"], Args),
    [print_release(R) || R <- Rs],
    case Rs of
        [] -> io:format(standard_error, "no releases~n", []);
        _  -> ok
    end,
    0.

print_release(#{~"id" := Id, ~"tag" := Tag, ~"ts" := Ts} = R) ->
    Marks = [case maps:get(~"reason", R, null) of
                 null -> " [withdrawn]";
                 Rs   -> [" [withdrawn: ", Rs, "]"]
             end || maps:get(~"withdrawn", R, false)]
        ++ [" [not counted]" || not maps:get(~"counted", R, true)],
    io:format("~ts  ~s  ~s~ts~ts~n",
              [Tag, date(Ts), Id, [[" ", T] || T <- [maps:get(~"title", R, null)],
                                              is_binary(T)], Marks]),
    [io:format("    ~ts~ts  ~s~n",
               [N, [[" (", P, ")"] || P <- [maps:get(~"platform", A, null)], is_binary(P)],
                human(L)])
     || #{~"name" := N, ~"length" := L} = A <- maps:get(~"assets", R, [])],
    ok.

date(Ts) when is_integer(Ts), Ts > 0 ->
    {{Y, M, D}, _} = calendar:system_time_to_universal_time(Ts, millisecond),
    io_lib:format("~4..0b-~2..0b-~2..0b", [Y, M, D]);
date(_) ->
    "----------".

human(N) when N >= 1048576 -> io_lib:format("~.1f MB", [N / 1048576]);
human(N) when N >= 1024    -> io_lib:format("~.1f KB", [N / 1024]);
human(N)                   -> io_lib:format("~b B", [N]).

%%%===================================================================
%%% download
%%%===================================================================

cmd_download(RepoArg, Tag0, F) ->
    Repo = repo_arg(RepoArg),
    {ok, Peer} = ssb_git_client:connect(),
    Rs = [R || {_, R} <- releases(Peer, Repo)],
    R = case Tag0 of
            none ->
                case [X || #{~"withdrawn" := false} = X <- Rs] of
                    [X | _] -> X;
                    []      -> fail("~s has no release that is not withdrawn", [Repo])
                end;
            _ ->
                Tag = tag_name(Tag0),
                case [X || #{~"tag" := T} = X <- Rs, T =:= Tag] of
                    [#{~"withdrawn" := true} = X | _] ->
                        case maps:is_key("--force", F) of
                            true  -> X;
                            false -> fail("~s was withdrawn: ~ts~n(--force downloads it anyway)",
                                          [Tag, string:trim(maps:get(~"reason", X,
                                                                     ~"no reason given"))])
                        end;
                    [X | _] -> X;
                    []      -> fail("no release of ~s for tag ~s", [Repo, Tag])
                end
        end,
    Assets = choose(maps:get(~"assets", R, []), F),
    Dir = maps:get("--dir", F, "."),
    ok = filelib:ensure_path(Dir),
    [download(Peer, A, Dir) || A <- Assets],
    0.

%% Which of a release's assets to fetch: --name, --all, or the ones for
%% --platform (default: this machine's).
choose(Assets, F) ->
    Avail = fun() -> lists:join(", ", [asset_label(A) || A <- Assets]) end,
    Picked = case F of
                 #{"--name" := N} ->
                     Name = unicode:characters_to_binary(N),
                     [A || #{~"name" := X} = A <- Assets, X =:= Name];
                 #{"--all" := true} ->
                     Assets;
                 _ ->
                     P = unicode:characters_to_binary(
                           maps:get("--platform", F, local_platform())),
                     [A || #{~"platform" := X} = A <- Assets, X =:= P]
             end,
    case {Picked, Assets} of
        {[], []} -> fail("the release has no assets", []);
        {[], _}  -> fail("no asset matches; the release has: ~ts", [Avail()]);
        _        -> Picked
    end.

asset_label(#{~"name" := N} = A) ->
    [N | [[" (", P, ")"] || P <- [maps:get(~"platform", A, null)], is_binary(P)]].

download(Peer, #{~"name" := Name, ~"link" := Link, ~"length" := Len,
                 ~"sha256" := Sha} = A, Dir) ->
    case ssb_git_releases:safe_name(Name) of
        true  -> ok;
        false -> fail("refusing to write an asset named ~p", [Name])
    end,
    Path = unicode:characters_to_binary(filename:join(Dir, Name)),
    case file:read_file(Path) of
        {ok, Old} ->
            case hex(crypto:hash(sha256, Old)) =:= string:lowercase(Sha) of
                true  -> io:format(standard_error, "~ts: already here~n", [Path]);
                false -> fail("~ts exists and is not this asset; move it away", [Path])
            end;
        {error, _} ->
            Ids = [Link | maps:get(~"chunks", A, [])],
            case ssb_git_remote:fetch_pieces(Peer, Ids) of
                {ok, Pieces} ->
                    Bytes = iolist_to_binary(Pieces),
                    check(Name, Bytes, Len, Sha),
                    Tmp = <<Path/binary, ".part">>,
                    ok = file:write_file(Tmp, Bytes),
                    ok = file:rename(Tmp, Path),
                    io:format("~ts~n", [Path]);
                {error, {not_on_node_or_peers, Missing}} ->
                    fail("~ts: ~b piece(s) not on this node or its peers yet: ~s~n"
                         "(they may still be replicating; try again later)",
                         [Name, length(Missing), lists:join(" ", Missing)]);
                {error, Reason} ->
                    fail("~ts: ~p", [Name, Reason])
            end
    end.

check(Name, Bytes, Len, Sha) ->
    case byte_size(Bytes) of
        Len -> ok;
        N   -> fail("~ts: ~b bytes, but the release says ~b", [Name, N, Len])
    end,
    case hex(crypto:hash(sha256, Bytes)) =:= string:lowercase(Sha) of
        true  -> ok;
        false -> fail("~ts: sha256 does not match the release", [Name])
    end.

local_platform() ->
    Os = string:lowercase(string:trim(os:cmd("uname -s"))),
    Arch = string:trim(os:cmd("uname -m")),
    Os ++ "-" ++ Arch.

%%%===================================================================
%%% Assets
%%%===================================================================

%% [{Name, Platform | null, Bytes}] for the files, read and checked before
%% anything is stored.
prepare(Files, F) ->
    Forced = case maps:get("--platform", F, none) of
                 none -> none;
                 P    -> unicode:characters_to_binary(P)
             end,
    Prepared = [prepare_file(File, Forced) || File <- Files],
    Names = [N || {N, _, _} <- Prepared],
    case Names -- lists:usort(Names) of
        []        -> Prepared;
        [Dup | _] -> fail("two files named ~ts", [Dup])
    end.

prepare_file(File, Forced) ->
    Name = unicode:characters_to_binary(filename:basename(File)),
    case ssb_git_releases:safe_name(Name) of
        true  -> ok;
        false -> fail("~ts is not a name an asset can have", [Name])
    end,
    Bytes = case file:read_file(File) of
                {ok, B}         -> B;
                {error, Reason} -> fail("~ts: ~s", [File, file:format_error(Reason)])
            end,
    Platform = case Forced of
                   none -> platform_of(Name);
                   P    -> P
               end,
    {Name, Platform, Bytes}.

%% <os>-<arch> from a name ending in one before a package extension, as
%% erlbutt's Makefile names its builds (uname -s, lowercased, and uname -m).
platform_of(Name) ->
    Re = "-((?:darwin|linux|freebsd|openbsd|netbsd|windows)-"
         "(?:arm64|aarch64|x86_64|amd64|i386|i686|riscv64))"
         "\\.(?:tar\\.gz|tgz|tar\\.xz|tar\\.zst|zip)$",
    case re:run(Name, Re, [{capture, all_but_first, binary}]) of
        {match, [P]} -> P;
        nomatch      -> null
    end.

upload(Peer, Prepared) ->
    [asset_json(Name, Platform, Bytes, ssb_git_push:store_file(Peer, Bytes))
     || {Name, Platform, Bytes} <- Prepared].

asset_json(Name, Platform, Bytes, [{Link, Size} | Rest]) ->
    {[{~"name", Name}]
     ++ [{~"platform", Platform} || Platform =/= null]
     ++ [{~"link", Link}, {~"size", Size}]
     ++ [{~"chunks", [I || {I, _} <- Rest]} || Rest =/= []]
     ++ [{~"length", byte_size(Bytes)},
         {~"sha256", hex(crypto:hash(sha256, Bytes))}]}.

hex(Bin) -> binary:encode_hex(Bin, lowercase).

%%%===================================================================
%%% The node
%%%===================================================================

%% The repo --remote points at, which must be this feed's.
my_repo(F) ->
    Repo = remote_repo(maps:get("--remote", F, "origin")),
    {ok, Peer} = ssb_git_client:connect(),
    Me = keys:pub_key_disp(),
    case ssb_git_client:call(Peer, [~"get"], [Repo]) of
        {ok, #{~"author" := Me, ~"content" := #{~"type" := ~"git-repo"}}} ->
            {Peer, Repo};
        {ok, #{~"content" := #{~"type" := ~"git-repo"}}} ->
            fail("~s is not your repo; only its author's releases count", [Repo]);
        {ok, _} ->
            fail("~s is not a git-repo message", [Repo]);
        {error, _} ->
            fail("repo ~s not found on this node", [Repo])
    end.

remote_repo(Remote) ->
    case ssb_git_local:git_quiet(["remote", "get-url", Remote]) of
        {0, Url} ->
            case ssb_git_remote:parse_url(string:trim(Url)) of
                {ok, Id} -> Id;
                error    -> fail("remote ~s is not an ssb:// repo", [Remote])
            end;
        _ ->
            fail("no remote ~s here (--remote names another)", [Remote])
    end.

%% ssb://%id, ssb:%id, a bare %id, or the name of a remote here.
repo_arg("%" ++ _ = Id) -> repo_arg("ssb://" ++ Id);
repo_arg(Arg) ->
    case ssb_git_remote:parse_url(Arg) of
        {ok, Id} ->
            Id;
        error ->
            case ssb_git_local:git_quiet(["remote", "get-url", Arg]) of
                {0, _} -> remote_repo(Arg);
                _      -> fail("not a repo: ~s (expected ssb://%<id>.sha256 "
                               "or a remote's name)", [Arg])
            end
    end.

%% [{Tag, Release}], counted only, newest first.
releases(Peer, Repo) ->
    [{T, R} || #{~"tag" := T} = R
                   <- call(Peer, [~"git", ~"releases"], [{[{~"repo", Repo}]}])].

call(Peer, Method, Args) ->
    case ssb_git_client:call(Peer, Method, Args) of
        {ok, V}         -> V;
        {error, Reason} -> fail("~s: ~p", [lists:join(".", Method), Reason])
    end.

publish(Peer, Content) ->
    case ssb_git_client:call(Peer, [~"publish"], [Content]) of
        {ok, #{~"key" := Key}} -> Key;
        {error, Msg}           -> fail("publish: ~ts", [fmt(Msg)])
    end.

notes(F) ->
    case maps:get("--notes", F, none) of
        none ->
            null;
        File ->
            case file:read_file(File) of
                {ok, <<>>}      -> null;
                {ok, B}         -> B;
                {error, Reason} -> fail("~s: ~s", [File, file:format_error(Reason)])
            end
    end.

fmt(B) when is_binary(B) -> B;
fmt(T)                   -> io_lib:format("~p", [T]).

usage() ->
    io:format(standard_error,
              "usage: git ssb release <tag> [--title T] [--notes FILE] [--platform P] [FILE...]~n"
              "       git ssb release add <release-id|tag> [--platform P] FILE...~n"
              "       git ssb release withdraw <release-id|tag> [--reason TEXT]~n"
              "       git ssb release reinstate <release-id|tag>~n"
              "       git ssb release list [<repo>] [--all]~n"
              "       git ssb release show <release-id|tag> [--print id|notes|reason|assets|json]~n"
              "       git ssb release download <repo> [<tag>] [--platform P | --name N | --all]~n"
              "                                [--dir D] [--force]~n~n"
              "Publishing works on the repo --remote (default origin) points at.~n", []).

%%%===================================================================
%%% Tests
%%%===================================================================
-ifdef(TEST).

parse_test_() ->
    [?_assertEqual({ok, ["v1", "a.tgz"], #{"--title" => "T"}},
                   parse(["v1", "--title", "T", "a.tgz"])),
     ?_assertEqual({ok, ["list"], #{"--all" => true}}, parse(["list", "--all"])),
     ?_assertMatch({error, _}, parse(["v1", "--title"])),
     ?_assertMatch({error, _}, parse(["v1", "--bogus"]))].

platform_of_test_() ->
    [?_assertEqual(~"darwin-arm64", platform_of(~"erlbutt-prod-v0.4.0-darwin-arm64.tar.gz")),
     ?_assertEqual(~"linux-x86_64", platform_of(~"erlbutt-dev-v0.4.0-linux-x86_64.tgz")),
     ?_assertEqual(null, platform_of(~"erlbutt-v0.4.0-src.tar.gz")),
     ?_assertEqual(null, platform_of(~"manual.pdf"))].

asset_json_test() ->
    {Props} = asset_json(~"x.tgz", ~"linux-x86_64", ~"abc",
                         [{~"&a", 2}, {~"&b", 1}]),
    ?assertEqual([~"name", ~"platform", ~"link", ~"size", ~"chunks", ~"length", ~"sha256"],
                 [K || {K, _} <- Props]),
    ?assertEqual(hex(crypto:hash(sha256, ~"abc")), proplists:get_value(~"sha256", Props)),
    {P2} = asset_json(~"m.pdf", null, ~"abc", [{~"&a", 3}]),
    ?assertEqual([~"name", ~"link", ~"size", ~"length", ~"sha256"], [K || {K, _} <- P2]).

choose_test_() ->
    As = [#{~"name" => ~"a", ~"platform" => ~"linux-x86_64"},
          #{~"name" => ~"b", ~"platform" => ~"darwin-arm64"},
          #{~"name" => ~"src"}],
    [?_assertMatch([#{~"name" := ~"b"}], choose(As, #{"--platform" => "darwin-arm64"})),
     ?_assertMatch([#{~"name" := ~"src"}], choose(As, #{"--name" => "src"})),
     ?_assertEqual(3, length(choose(As, #{"--all" => true}))),
     ?_assertThrow({release_failed, _}, choose(As, #{"--platform" => "plan9-mips"})),
     ?_assertThrow({release_failed, _}, choose([], #{"--all" => true}))].

-endif.
