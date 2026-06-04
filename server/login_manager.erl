-module(login_manager).
-export([start_login_manager/0]).

%%% LOGIN MANAGER (aula7 pattern — process with map state)


%% Spawns and registers the login_manager process with an empty map.
%% Side effect: process registered as 'login_manager'.
start_login_manager() ->
    Pid = spawn(fun() -> login_loop(#{}) end),
    register(login_manager, Pid),
    io:format("Login manager started.~n").

%% Main loop of the login_manager.
%% Receives {Request, From}, processes via handle_auth/2, replies and loops.
%% Input:  Map :: #{Username => {Password, LoggedIn :: boolean()}}
login_loop(Map) ->
    receive
        {Request, From} ->
            {Res, NewMap} = handle_auth(Request, Map),
            From ! {login_manager, Res},
            login_loop(NewMap)
    end.

%% Creates a new account. Fails if the username already exists.
%% Output: {ok, UpdatedMap} | {user_exists, Map}
handle_auth({create_account, Username, Passwd}, Map) ->
    case maps:find(Username, Map) of
        error ->
            {ok, maps:put(Username, {Passwd, false}, Map)};
        {ok, _} ->
            {user_exists, Map}
    end;

%% Verifies password and marks the user as online.
%% Output: {ok, UpdatedMap} | {already_logged_in | invalid_password | user_not_found, Map}
handle_auth({login, Username, Passwd}, Map) ->
    case maps:find(Username, Map) of
        {ok, {Passwd, false}} ->
            {ok, maps:put(Username, {Passwd, true}, Map)};
        {ok, {Passwd, true}} ->
            {already_logged_in, Map};
        {ok, {_, _}} ->
            {invalid_password, Map};
        error ->
            {user_not_found, Map}
    end;

%% Marks a user as offline in the map.
%% Output: {ok, UpdatedMap} | {not_logged_in | user_not_found, Map}
handle_auth({logout, Username}, Map) ->
    case maps:find(Username, Map) of
        {ok, {Passwd, true}} ->
            {ok, maps:put(Username, {Passwd, false}, Map)};
        {ok, {_, false}} ->
            {not_logged_in, Map};
        error ->
            {user_not_found, Map}
    end.