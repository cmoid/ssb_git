%% SPDX-License-Identifier: GPL-2.0-only
%%
%% Copyright (C) 2026 Commonwealth of Scuttlebutt
%%
%% Releases: a tag of a repo, pinned by hash, with build outputs attached
%% as blobs.  git-ssb had none; these types are ssb_git's own.
%%
%%   {type: git-release, repo, tag, tag_sha1?, commit_sha1, update,
%%    title?, text?, assets: [Asset]}
%%   {type: git-release-asset, release, assets: [Asset]}   a build added later
%%   {type: git-release-edit, release, withdrawn?, reason?, title?, text?}
%%
%%   Asset = {name, platform?, link, size, chunks?, length, sha256}
%%
%% An asset's {link, size, chunks} is a pack link's shape: link and size
%% describe the first piece, chunks the rest, and the file is their
%% concatenation.  length and sha256 describe the whole file.
%%
%% WHOSE MESSAGE COUNTS: a release counts when the repo's author published
%% it — the repo id is a message id, so it alone pins the key.  An asset
%% message or an edit counts when it comes from the author of the release
%% it names.  Anything else is kept and shown, marked as not counted.  A
%% release whose repo this node does not hold cannot be checked, and does
%% not count.
%%
%% Among what counts, the later message by sequence wins: for an asset,
%% per name; for an edit, per field.  reason belongs to withdrawn: it is
%% the reason of the edit that last set withdrawn, shown only while the
%% release is withdrawn, so a reinstated release has none and its notes
%% are never touched by a withdrawal.  Every counted message is in one feed,
%% so sequence orders them exactly where a timestamp would only claim to.
%%
%% An ssb_view over ssb_store, three tables, each row a pure function of
%% one message — an asset or edit can arrive before its release and simply
%% waits for it, and state is computed on read.  Plus an ssb_plugin:
%%   git.releases({repo, all?})  async -> releases, newest first
%%   git.release({id})           async -> one, with every asset and edit
-module(ssb_git_releases).

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").
-endif.

-behaviour(gen_server).
-behaviour(ssb_view).
-behaviour(ssb_plugin).

-include_lib("ssb/include/ssb.hrl").

-export([start_link/0]).
-export([view_version/0, view_load/0, view_reset/0, view_save/0, view_entry/1]).
-export([manifest/0, handle_rpc/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_continue/2,
         handle_info/2, terminate/2, code_change/3]).
-export([releases/2, release/1, safe_name/1]).

-define(SCHEMA_VERSION, 1).
-define(DDL,
        ["CREATE TABLE IF NOT EXISTS git_release("
         "  id          TEXT PRIMARY KEY,"
         "  repo        TEXT NOT NULL,"
         "  author      TEXT NOT NULL,"
         "  seq         INTEGER NOT NULL,"
         "  ts          NUMERIC NOT NULL DEFAULT 0,"
         "  tag         TEXT NOT NULL,"
         "  tag_sha1    TEXT,"
         "  commit_sha1 TEXT NOT NULL,"
         "  update_msg  TEXT,"
         "  title       TEXT,"
         "  text        TEXT) WITHOUT ROWID;",
         "CREATE INDEX IF NOT EXISTS ix_git_release_repo"
         "  ON git_release(repo, ts);",
         %% msg is the git-release itself for the assets it was published
         %% with, else the git-release-asset that added them
         "CREATE TABLE IF NOT EXISTS git_release_asset("
         "  msg      TEXT NOT NULL,"
         "  release  TEXT NOT NULL,"
         "  author   TEXT NOT NULL,"
         "  seq      INTEGER NOT NULL,"
         "  ts       NUMERIC NOT NULL DEFAULT 0,"
         "  name     TEXT NOT NULL,"
         "  platform TEXT,"
         "  link     TEXT NOT NULL,"
         "  size     INTEGER NOT NULL,"
         "  chunks   TEXT NOT NULL DEFAULT '',"  %% blob ids, space-separated
         "  length   INTEGER NOT NULL,"
         "  sha256   TEXT NOT NULL,"
         "  PRIMARY KEY (msg, name)) WITHOUT ROWID;",
         "CREATE INDEX IF NOT EXISTS ix_git_release_asset_release"
         "  ON git_release_asset(release, seq);",
         "CREATE TABLE IF NOT EXISTS git_release_edit("
         "  msg       TEXT PRIMARY KEY,"
         "  release   TEXT NOT NULL,"
         "  author    TEXT NOT NULL,"
         "  seq       INTEGER NOT NULL,"
         "  ts        NUMERIC NOT NULL DEFAULT 0,"
         "  withdrawn INTEGER,"                  %% 1, 0, or NULL: unchanged
         "  reason    TEXT,"
         "  title     TEXT,"
         "  text      TEXT) WITHOUT ROWID;",
         "CREATE INDEX IF NOT EXISTS ix_git_release_edit_release"
         "  ON git_release_edit(release, seq);"]).

-define(NAME_MAX, 255).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%%%===================================================================
%%% ssb_view callbacks (run in the view_manager process)
%%%===================================================================

view_version() -> 1.

view_load() ->
    case ssb_store:complete(?MODULE) of
        true  -> ok;
        false -> empty
    end.

view_reset() ->
    _ = ssb_store:clear_complete(?MODULE),
    _ = ssb_store:exec("DELETE FROM git_release;"),
    _ = ssb_store:exec("DELETE FROM git_release_asset;"),
    _ = ssb_store:exec("DELETE FROM git_release_edit;"),
    ok.

view_save() ->
    _ = ssb_store:mark_complete(?MODULE),
    ok.

view_entry(#message{} = Msg) ->
    {Releases, Assets, Edits} = rows(Msg),
    [catch ssb_store:write("INSERT OR REPLACE INTO git_release"
                           "(id, repo, author, seq, ts, tag, tag_sha1,"
                           " commit_sha1, update_msg, title, text)"
                           " VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)", R)
     || R <- Releases],
    [catch ssb_store:write("INSERT OR REPLACE INTO git_release_asset"
                           "(msg, release, author, seq, ts, name, platform,"
                           " link, size, chunks, length, sha256)"
                           " VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)", R)
     || R <- Assets],
    [catch ssb_store:write("INSERT OR REPLACE INTO git_release_edit"
                           "(msg, release, author, seq, ts, withdrawn, reason,"
                           " title, text)"
                           " VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)", R)
     || R <- Edits],
    ok;
view_entry(_) ->
    ok.

%%%===================================================================
%%% ssb_plugin callbacks
%%%===================================================================

manifest() ->
    [{[~"git", ~"releases"], async, owner},
     {[~"git", ~"release"], async, owner}].

handle_rpc([~"git", ~"releases"], [{Opts}], _Caller) ->
    case ?pgv(~"repo", Opts) of
        Repo when is_binary(Repo) ->
            Which = case ?pgv(~"all", Opts) of true -> all; _ -> counted end,
            {reply, [to_json(R) || R <- releases(Repo, Which)]};
        _ ->
            {error, ~"git.releases takes {repo, all?}"}
    end;
handle_rpc([~"git", ~"release"], [{Opts}], _Caller) ->
    case release(?pgv(~"id", Opts)) of
        {ok, R}            -> {reply, to_json(R)};
        {error, not_found} -> {error, ~"release not found"}
    end;
handle_rpc([~"git", Method], _Args, _Caller) ->
    {error, <<"git.", Method/binary, ": bad arguments">>}.

%%%===================================================================
%%% gen_server callbacks
%%%===================================================================

init([]) ->
    ok = ssb_store:declare(?MODULE, ?SCHEMA_VERSION, ?DDL),
    {ok, #{}, {continue, register}}.

handle_continue(register, State) ->
    ensure_registered(State).

handle_call(_Request, _From, State) -> {reply, ok, State}.
handle_cast(_Msg, State) -> {noreply, State}.
handle_info(ensure_registered, State) ->
    ensure_registered(State);
handle_info(_Info, State) ->
    {noreply, State}.

ensure_registered(State) ->
    case ssb_view:ensure_registered(?MODULE) of
        ok    -> ok;
        retry -> erlang:send_after(2000, self(), ensure_registered)
    end,
    {noreply, State}.
terminate(_Reason, _State) -> ok.
code_change(_OldVsn, State, _Extra) -> {ok, State}.

%%%===================================================================
%%% Reads
%%%===================================================================

%% A repo's releases, newest first, each with its state folded in.
%% Which: counted (only the repo author's) | all.
releases(Repo, Which) ->
    Owner = owner(Repo),
    All = [with_state(row_map(R), Owner)
           || R <- q("SELECT " ++ release_cols() ++ " FROM git_release"
                     " WHERE repo=?1 ORDER BY ts DESC, seq DESC, id", [Repo])],
    [R || #{counted := C} = R <- All, Which =:= all orelse C].

%% One release, with every asset and edit anyone published for it.
release(Id) when is_binary(Id) ->
    case q("SELECT " ++ release_cols() ++ " FROM git_release WHERE id=?1", [Id]) of
        [Row] ->
            #{repo := Repo} = R = row_map(Row),
            {ok, with_state(R, owner(Repo))};
        _ ->
            {error, not_found}
    end;
release(_) ->
    {error, not_found}.

release_cols() ->
    "id, repo, author, seq, ts, tag, tag_sha1, commit_sha1, update_msg, title, text".

row_map([Id, Repo, Author, Seq, Ts, Tag, TagSha, CommitSha, Update, Title, Text]) ->
    #{id => Id, repo => Repo, author => Author, seq => Seq, ts => Ts, tag => Tag,
      tag_sha1 => TagSha, commit_sha1 => CommitSha, update => Update,
      title => Title, text => Text}.

with_state(#{id := Id, author := Author} = R, Owner) ->
    Assets = [#{msg => M, author => A, seq => S, ts => Ts, name => N,
                platform => P, link => L, size => Sz,
                chunks => binary:split(C, <<" ">>, [global, trim_all]),
                length => Len, sha256 => H, counted => A =:= Author}
              || [M, A, S, Ts, N, P, L, Sz, C, Len, H]
                     <- q("SELECT msg, author, seq, ts, name, platform, link, size,"
                          " chunks, length, sha256 FROM git_release_asset"
                          " WHERE release=?1 ORDER BY seq, msg, name", [Id])],
    Edits = [#{msg => M, author => A, seq => S, ts => Ts, withdrawn => bool(W),
               reason => Rs, title => T, text => X, counted => A =:= Author}
             || [M, A, S, Ts, W, Rs, T, X]
                    <- q("SELECT msg, author, seq, ts, withdrawn, reason, title, text"
                         " FROM git_release_edit WHERE release=?1"
                         " ORDER BY seq, msg", [Id])],
    state(R#{counted => Owner =/= undefined andalso Author =:= Owner,
             assets => Assets, edits => Edits}).

%% Pure.  current: the counted assets, the latest of each name winning;
%% withdrawn, title, text: the latest counted edit that sets each; reason:
%% that of the edit that set withdrawn, while it is true.
state(#{assets := Assets, edits := Edits, title := Title0, text := Text0} = R) ->
    Current = lists:foldl(fun(#{name := N} = A, Acc) ->
                                  lists:keystore(N, 1, Acc, {N, A})
                          end, [],
                          lists:sort(fun(#{seq := A}, #{seq := B}) -> A =< B end,
                                     [A || #{counted := true} = A <- Assets])),
    Counted = [E || #{counted := true} = E <- Edits],
    {Withdrawn, Reason} =
        last([{W, case maps:get(reason, E, undefined) of
                      Rs when W, is_binary(Rs) -> Rs;
                      _                        -> undefined
                  end}
              || #{withdrawn := W} = E <- Counted, is_boolean(W)],
             {false, undefined}),
    R#{current => [A || {_, A} <- Current],
       withdrawn => Withdrawn,
       reason => Reason,
       title => last([T || #{title := T} <- Counted, is_binary(T)], Title0),
       text => last([X || #{text := X} <- Counted, is_binary(X)], Text0)}.

last([], Default) -> Default;
last(L, _)        -> lists:last(L).

bool(1) -> true;
bool(0) -> false;
bool(_) -> undefined.

owner(Repo) ->
    case q("SELECT author FROM git_repo WHERE id=?1", [Repo]) of
        [[A]] -> A;
        _     -> undefined
    end.

to_json(#{assets := Assets, edits := Edits, current := Current} = R) ->
    {[{~"id", maps:get(id, R)},
      {~"repo", maps:get(repo, R)},
      {~"author", maps:get(author, R)},
      {~"ts", maps:get(ts, R)},
      {~"tag", maps:get(tag, R)},
      {~"commit_sha1", maps:get(commit_sha1, R)},
      {~"counted", maps:get(counted, R)},
      {~"withdrawn", maps:get(withdrawn, R)}]
     ++ opt([{~"reason", reason}, {~"tag_sha1", tag_sha1}, {~"update", update},
             {~"title", title}, {~"text", text}], R)
     ++ [{~"assets", [asset_json(A) || A <- Current]},
         {~"all_assets", [asset_json(A) || A <- Assets]},
         {~"edits", [{[{~"msg", M}, {~"author", A}, {~"ts", Ts}, {~"counted", C}]
                      ++ [{~"withdrawn", W} || is_boolean(W)]
                      ++ opt([{~"reason", reason}, {~"title", title},
                              {~"text", text}], E)}
                     || #{msg := M, author := A, ts := Ts, counted := C,
                          withdrawn := W} = E <- Edits]}]}.

asset_json(A) ->
    {[{~"name", maps:get(name, A)}]
     ++ opt([{~"platform", platform}], A)
     ++ [{~"link", maps:get(link, A)}, {~"size", maps:get(size, A)}]
     ++ [{~"chunks", Cs} || Cs <- [maps:get(chunks, A)], Cs =/= []]
     ++ [{~"length", maps:get(length, A)}, {~"sha256", maps:get(sha256, A)},
         {~"msg", maps:get(msg, A)}, {~"counted", maps:get(counted, A)}]}.

opt(Fields, M) ->
    [{K, V} || {K, F} <- Fields, V <- [maps:get(F, M, undefined)], is_binary(V)].

q(Sql, Params) ->
    try ssb_store:q(Sql, Params) of
        L when is_list(L) -> L;
        _                 -> []
    catch _:_ -> []          %% store down: no index, never a crash
    end.

%%%===================================================================
%%% Rows
%%%===================================================================

%% {[ReleaseRow], [AssetRow], [EditRow]} for one message.
rows(#message{id = Id, author = Author, sequence = Seq, timestamp = Ts,
              received = Recv, content = {Props}})
  when is_binary(Id), is_binary(Author), is_integer(Seq) ->
    T = sort_ts(Ts, Recv),
    case ?pgv(~"type", Props) of
        ~"git-release" ->
            Repo = msg_id(?pgv(~"repo", Props)),
            Tag = text_or_null(?pgv(~"tag", Props)),
            Commit = sha1(?pgv(~"commit_sha1", Props)),
            case Repo =/= null andalso Tag =/= null andalso Commit =/= null of
                true ->
                    {[[Id, Repo, Author, Seq, T, Tag, sha1(?pgv(~"tag_sha1", Props)),
                       Commit, msg_id(?pgv(~"update", Props)),
                       text_or_null(?pgv(~"title", Props)),
                       text_or_null(?pgv(~"text", Props))]],
                     assets(Id, Id, Author, Seq, T, ?pgv(~"assets", Props)),
                     []};
                false ->
                    {[], [], []}
            end;
        ~"git-release-asset" ->
            case msg_id(?pgv(~"release", Props)) of
                null -> {[], [], []};
                Rel  -> {[], assets(Id, Rel, Author, Seq, T, ?pgv(~"assets", Props)), []}
            end;
        ~"git-release-edit" ->
            W = int_bool(?pgv(~"withdrawn", Props)),
            Reason = text_or_null(?pgv(~"reason", Props)),
            Title = text_or_null(?pgv(~"title", Props)),
            Text = text_or_null(?pgv(~"text", Props)),
            case {msg_id(?pgv(~"release", Props)), {W, Title, Text}} of
                {null, _}                -> {[], [], []};
                %% a reason with no withdrawn changes nothing
                {_, {null, null, null}}  -> {[], [], []};
                {Rel, _}                 -> {[], [], [[Id, Rel, Author, Seq, T, W, Reason,
                                                       Title, Text]]}
            end;
        _ ->
            {[], [], []}
    end;
rows(_) ->
    {[], [], []}.

%% One row per well-formed asset, the first of a name winning within a
%% message (the key is (msg, name)).  A malformed asset is skipped, not
%% the message: the rest of a release is still a release.
assets(Msg, Rel, Author, Seq, Ts, List) when is_list(List) ->
    lists:reverse(
      lists:foldl(
        fun({E}, Acc) ->
                case asset(E) of
                    {ok, [Name | _] = A} ->
                        case lists:any(fun(R) -> lists:nth(6, R) =:= Name end, Acc) of
                            true  -> Acc;
                            false -> [[Msg, Rel, Author, Seq, Ts | A] | Acc]
                        end;
                    error ->
                        Acc
                end;
           (_, Acc) ->
                Acc
        end, [], List));
assets(_, _, _, _, _, _) ->
    [].

%% {ok, [Name, Platform, Link, Size, Chunks, Length, Sha256]} | error
asset(E) ->
    Name = ?pgv(~"name", E),
    Link = ?pgv(~"link", E),
    Size = ?pgv(~"size", E),
    Chunks = case ?pgv(~"chunks", E) of
                 undefined -> [];
                 Cs        -> Cs
             end,
    Length = ?pgv(~"length", E),
    Sha = ?pgv(~"sha256", E),
    case safe_name(Name) andalso is_blob(Link) andalso is_count(Size)
        andalso is_list(Chunks) andalso lists:all(fun is_blob/1, Chunks)
        andalso is_count(Length) andalso is_hex64(Sha) of
        true ->
            {ok, [Name, text_or_null(?pgv(~"platform", E)), Link, Size,
                  iolist_to_binary(lists:join(<<" ">>, Chunks)), Length,
                  string:lowercase(Sha)]};
        false ->
            error
    end.

%% A name a download can write as-is: one path component, not hidden,
%% no control characters.
safe_name(N) when is_binary(N), N =/= <<>>, byte_size(N) =< ?NAME_MAX ->
    binary:match(N, [<<"/">>, <<"\\">>, <<0>>]) =:= nomatch
        andalso binary:first(N) =/= $.
        andalso lists:all(fun(C) -> C >= 32 andalso C =/= 127 end, binary_to_list(N));
safe_name(_) ->
    false.

is_blob(<<"&", B64:44/binary, ".sha256">>) ->
    try byte_size(base64:decode(B64)) =:= 32 catch _:_ -> false end;
is_blob(_) ->
    false.

is_count(N) -> is_integer(N) andalso N >= 0.

is_hex64(<<H:64/binary>>) ->
    lists:all(fun(C) -> (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f)
                            orelse (C >= $A andalso C =< $F) end, binary_to_list(H));
is_hex64(_) ->
    false.

sha1(<<H:40/binary>>) ->
    case lists:all(fun(C) -> (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) end,
                   binary_to_list(H)) of
        true  -> H;
        false -> null
    end;
sha1(_) ->
    null.

int_bool(true)  -> 1;
int_bool(false) -> 0;
int_bool(_)     -> null.

text_or_null(B) when is_binary(B), B =/= <<>> -> B;
text_or_null(_)                                -> null.

msg_id(<<"%", _/binary>> = B) ->
    case binary:longest_common_suffix([B, ~".sha256"]) of
        7 -> B;
        _ -> null
    end;
msg_id(_) ->
    null.

%% min(claimed, received), as ssb_git_repos does and for the same reason.
sort_ts(Ts, Recv) ->
    case {num(Ts), num(Recv)} of
        {undefined, undefined} -> 0;
        {undefined, R}         -> R;
        {T, undefined}         -> T;
        {T, R}                 -> min(T, R)
    end.

num(N) when is_integer(N) -> N;
num(N) when is_float(N)   -> trunc(N);
num(_)                    -> undefined.

%%%===================================================================
%%% Tests
%%%===================================================================
-ifdef(TEST).

-define(REPO, ~"%repo0000000000000000000000000000000000000000=.sha256").
-define(REL,  ~"%rel00000000000000000000000000000000000000000=.sha256").
-define(SHA1, ~"0123456789abcdef0123456789abcdef01234567").
-define(SHA256, ~"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef").

blob(C) -> <<"&", (base64:encode(binary:copy(<<C>>, 32)))/binary, ".sha256">>.

msg(Id, Author, Seq, Content) ->
    #message{id = Id, author = Author, sequence = Seq, timestamp = 100 + Seq,
             received = 200 + Seq, content = {Content}}.

asset_props(Name) ->
    [{~"name", Name}, {~"platform", ~"darwin-arm64"}, {~"link", blob($a)},
     {~"size", 10}, {~"chunks", [blob($b)]}, {~"length", 20}, {~"sha256", ?SHA256}].

release_rows_test_() ->
    Base = [{~"type", ~"git-release"}, {~"repo", ?REPO}, {~"tag", ~"v1"},
            {~"commit_sha1", ?SHA1}],
    [?_assertEqual({[[~"%r", ?REPO, ~"@a", 3, 103, ~"v1", null, ?SHA1, null, null, null]],
                    [], []},
                   rows(msg(~"%r", ~"@a", 3, Base))),
     ?_assertMatch({[_], [[~"%r", ~"%r", ~"@a", 3, 103, ~"x.tar.gz", ~"darwin-arm64",
                           _, 10, _, 20, ?SHA256]], []},
                   rows(msg(~"%r", ~"@a", 3,
                            Base ++ [{~"assets", [{asset_props(~"x.tar.gz")}]}]))),
     %% no tag, no commit, or no repo: not a release
     ?_assertEqual({[], [], []},
                   rows(msg(~"%r", ~"@a", 3, lists:keydelete(~"tag", 1, Base)))),
     ?_assertEqual({[], [], []},
                   rows(msg(~"%r", ~"@a", 3, lists:keyreplace(~"commit_sha1", 1, Base,
                                                              {~"commit_sha1", ~"zz"})))),
     ?_assertEqual({[], [], []},
                   rows(msg(~"%r", ~"@a", 3, lists:keydelete(~"repo", 1, Base))))].

asset_rows_test_() ->
    Add = fun(As) -> rows(msg(~"%m", ~"@a", 4, [{~"type", ~"git-release-asset"},
                                               {~"release", ?REL},
                                               {~"assets", As}])) end,
    [?_assertMatch({[], [[~"%m", ?REL, ~"@a", 4, _, ~"x", _, _, _, _, _, _]], []},
                   Add([{asset_props(~"x")}])),
     %% malformed assets are dropped, the good one kept
     ?_assertMatch({[], [[_, _, _, _, _, ~"ok" | _]], []},
                   Add([{lists:keydelete(~"sha256", 1, asset_props(~"bad1"))},
                        {asset_props(~"../etc/passwd")},
                        {asset_props(~".hidden")},
                        {lists:keyreplace(~"chunks", 1, asset_props(~"bad2"),
                                          {~"chunks", [~"%notablob"]})},
                        {asset_props(~"ok")}])),
     %% a name twice in one message: the first stands
     ?_assertMatch({[], [[_, _, _, _, _, ~"x", _, _, 10 | _]], []},
                   Add([{asset_props(~"x")},
                        {lists:keyreplace(~"size", 1, asset_props(~"x"), {~"size", 99})}])),
     %% no chunks is fine
     ?_assertMatch({[], [[_, _, _, _, _, ~"x", _, _, _, <<>> | _]], []},
                   Add([{lists:keydelete(~"chunks", 1, asset_props(~"x"))}]))].

edit_rows_test_() ->
    Edit = fun(Props) -> rows(msg(~"%e", ~"@a", 5,
                                  [{~"type", ~"git-release-edit"},
                                   {~"release", ?REL} | Props])) end,
    [?_assertEqual({[], [], [[~"%e", ?REL, ~"@a", 5, 105, 1, ~"why", null, null]]},
                   Edit([{~"withdrawn", true}, {~"reason", ~"why"}])),
     ?_assertEqual({[], [], [[~"%e", ?REL, ~"@a", 5, 105, null, null, null, ~"new"]]},
                   Edit([{~"text", ~"new"}])),
     %% an edit that changes nothing is not indexed; a bare reason is nothing
     ?_assertEqual({[], [], []}, Edit([])),
     ?_assertEqual({[], [], []}, Edit([{~"reason", ~"why"}]))].

a(Name, Seq, Counted) ->
    #{name => Name, seq => Seq, counted => Counted, msg => integer_to_binary(Seq)}.

e(Seq, W, Reason, Counted) ->
    #{seq => Seq, withdrawn => W, reason => Reason, title => undefined,
      text => undefined, counted => Counted}.

state_test_() ->
    Base = #{title => ~"T", text => ~"notes"},
    [%% the later asset of a name wins; uncounted ones never do
     ?_assertMatch(#{current := [#{name := ~"x", seq := 5}, #{name := ~"y", seq := 2}]},
                   state(Base#{assets => [a(~"x", 1, true), a(~"y", 2, true),
                                          a(~"x", 5, true), a(~"x", 9, false)],
                               edits => []})),
     ?_assertMatch(#{withdrawn := false, reason := undefined, text := ~"notes"},
                   state(Base#{assets => [], edits => []})),
     %% withdrawing gives a reason and leaves the notes alone
     ?_assertMatch(#{withdrawn := true, reason := ~"bad", text := ~"notes"},
                   state(Base#{assets => [], edits => [e(1, true, ~"bad", true)]})),
     %% reinstated: no reason, notes as they were
     ?_assertMatch(#{withdrawn := false, reason := undefined, text := ~"notes"},
                   state(Base#{assets => [], edits => [e(1, true, ~"bad", true),
                                                       e(2, false, ~"stale", true)]})),
     %% withdrawn again without a reason: the old one does not come back
     ?_assertMatch(#{withdrawn := true, reason := undefined},
                   state(Base#{assets => [], edits => [e(1, true, ~"bad", true),
                                                       e(2, false, undefined, true),
                                                       e(3, true, undefined, true)]})),
     %% a third party's withdrawal does not count
     ?_assertMatch(#{withdrawn := false, reason := undefined},
                   state(Base#{assets => [], edits => [e(1, true, ~"bad", false)]}))].

safe_name_test_() ->
    [?_assert(safe_name(~"erlbutt-prod-v0.4.0-darwin-arm64.tar.gz")),
     ?_assertNot(safe_name(~"a/b")),
     ?_assertNot(safe_name(~"..")),
     ?_assertNot(safe_name(~".bashrc")),
     ?_assertNot(safe_name(<<"a\nb">>)),
     ?_assertNot(safe_name(<<>>)),
     ?_assertNot(safe_name(undefined))].

-endif.
