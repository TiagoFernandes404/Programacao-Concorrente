-module(server).
-export([start/0, start/1]).

%% Starts the server on the default port (5550).
start() -> start(5550).

%% Starts the server on a given port.
%% Launches login_manager and game_manager, opens a TCP socket, then loops accepting connections.
%% Input:  Port :: integer()
%% Output: does not return
start(Port) ->
    io:format("Starting server on port ~p...~n", [Port]),
    login_manager:start_login_manager(),
    game_manager:start_game_manager(),
    {ok, LSock} = gen_tcp:listen(Port, [{packet, line}, {reuseaddr, true}, {active, true}]),
    io:format("Server ready. Waiting for connections...~n"),
    acceptor(LSock).

%% Accepts a new TCP connection and spawns a new acceptor in parallel.
%% The current process becomes the worker for that connection.
%% Input:  LSock :: socket()
acceptor(LSock) ->
    case gen_tcp:accept(LSock) of
        {ok, Sock} ->
            io:format("New connection accepted.~n"),
            spawn(fun() -> acceptor(LSock) end),
            worker(Sock, none);
        {error, closed} ->
            ok;
        {error, Reason} ->
            io:format("Accept error: ~p~n", [Reason])
    end.

%% Main loop for each TCP connection.
%% Receives lines from the client, dispatches the command, sends the reply and loops.
%% On disconnect or error, performs automatic logout if needed.
%% Input:  Sock :: socket(), State :: none | {logged_in, Username}
%% Output: ok
worker(Sock, State) ->
    receive
        {tcp, Sock, Data} ->
            Line = string:trim(Data),
            {Reply, NewState} = handle_command(Line, State),
            gen_tcp:send(Sock, Reply ++ "\n"),
            worker(Sock, NewState);

        {game_manager, joined_game, GamePid} ->
            GamePid ! {wait_start, self()},
            worker(Sock, {waiting_game, GamePid, State});

        {game_manager, game_start, N, _Players} ->
            gen_tcp:send(Sock, "GAME_START " ++ integer_to_list(N) ++ "\n"),
            {waiting_game, GamePid, {logged_in, Username}} = State,
            worker(Sock, {in_game, Username, GamePid});

        {game_manager, game_pending} ->
            gen_tcp:send(Sock, "GAME_PENDING\n"),
            worker(Sock, State);

        {game_manager, game_created_waiting} ->
            gen_tcp:send(Sock, "GAME_CREATED_WAITING\n"),
            worker(Sock, State);

        {game_state, Msg} ->
            gen_tcp:send(Sock, "STATE " ++ Msg ++ "\n"),
            worker(Sock, State);

        {game_manager, player_left, Username} ->
            gen_tcp:send(Sock, "PLAYER_LEFT " ++ Username ++ "\n"),
            worker(Sock, State);

        {game_manager, game_over, Scores} ->
            ScoreStr = string:join(
                [U ++ ":" ++ integer_to_list(S) || {U, S} <- Scores], ","),
            gen_tcp:send(Sock, "GAME_OVER " ++ ScoreStr ++ "\n"),
            Username = case State of
                {in_game, U, _} -> U;
                {logged_in, U}  -> U
            end,
            worker(Sock, {logged_in, Username});

        {game_manager, game_over} ->
            gen_tcp:send(Sock, "GAME_OVER\n"),
            Username = case State of
                {in_game, U, _} -> U;
                {logged_in, U}  -> U
            end,
            worker(Sock, {logged_in, Username});

        {tcp_closed, Sock} ->
            handle_disconnect(State);

        {tcp_error, Sock, _} ->
            handle_disconnect(State)
    end.

%% Cleans up state on disconnect. Logs out the user if authenticated.
%% Input:  State :: none | {logged_in, Username}
%% Output: ok
handle_disconnect(none) -> ok;
handle_disconnect({logged_in, Username}) ->
    io:format("Player ~p disconnected from lobby.~n", [Username]),
    game_manager ! {leave_queue, Username},
    login_manager ! {{logout, Username}, self()},
    receive
        {login_manager, _} -> ok
    end;
handle_disconnect({waiting_game, GamePid, {logged_in, Username}}) ->
    io:format("Player ~p disconnected while waiting for game start.~n", [Username]),
    GamePid ! {leave, Username},
    login_manager ! {{logout, Username}, self()},
    receive
        {login_manager, _} -> ok
    end;
handle_disconnect({in_game, Username, GamePid}) ->
    io:format("Player ~p disconnected mid-game.~n", [Username]),
    GamePid ! {leave, Username},
    login_manager ! {{logout, Username}, self()},
    receive
        {login_manager, _} -> ok
    end.

%% Parses a line from the client and dispatches to the appropriate handler.
%% Protocol: "COMMAND [arg1] [arg2]" separated by spaces.
%% Input:  Line :: string(), State :: none | {logged_in, Username}
%% Output: {Reply :: string(), NewState}
handle_command(Line, State) ->
    Tokens = string:split(Line, " ", all),
    case Tokens of
        ["REGISTER", User, Pass] ->
            handle_register(User, Pass, State);
        ["LOGIN", User, Pass] ->
            handle_login(User, Pass, State);
        ["LOGOUT"] ->
            handle_logout(State);
        ["PLAY"] ->
            handle_play(State);
        ["TOP"] ->
            handle_top(State);
        ["INPUT", _User, Key, Action] ->
            case State of
                {in_game, Username, GamePid} ->
                    GamePid ! {input, Username, list_to_atom(Key), list_to_atom(Action)};
                _ -> ok
            end,
            {"OK", State};
        _ ->
            {"ERROR unknown_command", State}
    end.

%% Registers a new account in the login_manager.
%% Input:  User :: string(), Pass :: string(), State :: any()
%% Output: {"OK registered", State} | {"ERROR user_exists", State}
handle_register(User, Pass, State) ->
    login_manager ! {{create_account, User, Pass}, self()},
    receive
        {login_manager, ok} ->
            {"OK registered", State};
        {login_manager, user_exists} ->
            {"ERROR user_exists", State}
    end.

%% Authenticates a user. Only allowed when State is 'none'.
%% Input:  User :: string(), Pass :: string(), State :: none | {logged_in, _}
%% Output: {"OK logged_in", {logged_in, User}} | {"ERROR ...", State}
handle_login(User, Pass, none) ->
    login_manager ! {{login, User, Pass}, self()},
    receive
        {login_manager, ok} ->
            {"OK logged_in", {logged_in, User}};
        {login_manager, invalid_password} ->
            {"ERROR invalid_password", none};
        {login_manager, user_not_found} ->
            {"ERROR user_not_found", none};
        {login_manager, already_logged_in} ->
            {"ERROR already_logged_in", none}
    end;
handle_login(_, _, State = {logged_in, _}) ->
    {"ERROR already_logged_in", State}.

%% Logs out the authenticated user.
%% Input:  State :: {logged_in, Username} | none
%% Output: {"OK logged_out", none} | {"ERROR not_logged_in", none}
handle_logout({logged_in, Username}) ->
    login_manager ! {{logout, Username}, self()},
    receive
        {login_manager, ok} ->
            {"OK logged_out", none};
        {login_manager, _} ->
            {"ERROR logout_failed", {logged_in, Username}}
    end;
handle_logout(none) ->
    {"ERROR not_logged_in", none}.

%% Places the player in the waiting queue to join a match.
%% Input:  State :: {logged_in, Username} | none
%% Output: game_manager response | {"ERROR not_logged_in", none}
handle_play({logged_in, Username}) ->
    game_manager ! {join, Username, self(), self()},
    receive
        {game_manager, waiting} ->
            {"WAITING", {logged_in, Username}};
        {game_manager, game_pending} ->
            {"GAME_PENDING", {logged_in, Username}};
        {game_manager, game_created_waiting} ->
            {"GAME_CREATED_WAITING", {logged_in, Username}}
    end;
handle_play(none) ->
    {"ERROR not_logged_in", none}.

%% Returns the ranking (top players) to the client.
%% Input:  State :: any()
%% Output: {"TOP_LIST ...", State}
handle_top(State) ->
    game_manager ! {get_top, self()},
    receive
        {game_manager, []} ->
            {"TOP_LIST empty", State};
        {game_manager, Top} ->
            Entries = lists:map(fun({User, Score}) ->
                User ++ ":" ++ integer_to_list(Score)
            end, Top),
            {"TOP_LIST " ++ string:join(Entries, ","), State}
    end.
