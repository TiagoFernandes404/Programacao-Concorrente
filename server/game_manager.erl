-module(game_manager).
-export([start_game_manager/0]).

-define(SIMULTANEOUS_GAMES, 4).

%% Spawns and registers the game_manager process with empty initial state.
%% Side effect: process registered as 'game_manager'.
start_game_manager() ->
    Pid = spawn(fun() -> game_manager_loop([], [], undefined, 0, [], []) end),
    register(game_manager, Pid),
    io:format("Game manager started.~n").

start_timer() -> spawn(fun() -> % timer de 30 segundos para esperar um possível 4º jogador
                                receive 
                                    cancel -> ok
                                after 30000 -> 
                                    game_manager ! {start_game_timeout} 
                                end end).

cancel_timer(undefined) -> ok;
cancel_timer(Pid)       -> Pid ! cancel.

%% Main loop of the game_manager.
%% Handle of join queues and get_top requests.
%% Input:  State :: #{queue => list(), top => list(), timer => undefined}
game_manager_loop(PlayersWaiting, TopPlayers, Timer, Running, Pending, AllGames) ->
    receive
        {join, Username, PlayerPid, From} ->
            NewQueue = enqueue(PlayersWaiting, {Username, PlayerPid}),
            N = queue_length(NewQueue),

            case N of
                4 ->
                    cancel_timer(Timer),
                    case launch_game(NewQueue, 4, Running, Pending) of
                        {started, GamePid, Rest, Running1, Pending1} ->
                            From ! {game_manager, game_pending},
                            game_manager_loop(Rest, TopPlayers, undefined, Running1, Pending1, [GamePid | AllGames]);
                            
                        {pending, GamePid, Rest, Running1, Pending1} ->
                            From ! {game_manager, game_created_waiting},
                            game_manager_loop(Rest, TopPlayers, undefined, Running1, Pending1, [GamePid | AllGames])
                    end;

                3 when Timer =:= undefined ->
                    TimerPid = start_timer(),
                    {_, Players} = dequeue(NewQueue, 3),
                    [Pid ! {game_manager, game_pending} || {_, Pid} <- Players],
                    From ! {game_manager, game_pending},
                    game_manager_loop(NewQueue, TopPlayers, TimerPid, Running, Pending, AllGames);

                _ ->
                    From ! {game_manager, waiting},
                    game_manager_loop(NewQueue, TopPlayers, Timer, Running, Pending, AllGames)
            end;

        {leave_queue, Username} ->
            NewQueue = remove_from_queue(PlayersWaiting, Username),
            game_manager_loop(NewQueue, TopPlayers, Timer, Running, Pending, AllGames);

        {start_game_timeout} ->
            N = queue_length(PlayersWaiting),
            case N >= 3 of
                true ->
                    case launch_game(PlayersWaiting, N, Running, Pending) of
                        {started, GamePid, Rest, Running1, Pending1} ->
                            game_manager_loop(Rest, TopPlayers, undefined, Running1, Pending1, [GamePid | AllGames]);
                       
                        {pending, GamePid, Rest, Running1, Pending1} ->
                            game_manager_loop(Rest, TopPlayers, undefined, Running1, Pending1, [GamePid | AllGames])
                    end;
                false ->
                    game_manager_loop(PlayersWaiting, TopPlayers, undefined, Running, Pending, AllGames)
            end;

        {game_finished, Score} ->
            NewTop = update_top(Score, TopPlayers),
            io:format("Game finished~n"),
            case Pending of
                [GamePid1 | Rest] ->
                    GamePid1 ! start,
                    game_manager_loop(PlayersWaiting, NewTop, Timer, Running, Rest, AllGames);
                [] ->
                    game_manager_loop(PlayersWaiting, NewTop, Timer, Running - 1, Pending, AllGames)
            end;

        {get_top, From} ->
            From ! {game_manager, TopPlayers},
            game_manager_loop(PlayersWaiting, TopPlayers, Timer, Running, Pending, AllGames)
    end.

launch_game(PlayersWaiting, N, Running, Pending) ->
    {Rest, Players} = dequeue(PlayersWaiting, N),
    ManagerPid = self(),
    GamePid = spawn(fun() -> game_loop:start(Players, ManagerPid) end),
    [PlayerPid ! {game_manager, joined_game, GamePid} || {_, PlayerPid} <- Players],
    if
        Running < ?SIMULTANEOUS_GAMES ->
            GamePid ! start,
            {started, GamePid, Rest, Running + 1, Pending};
        true ->
            {pending, GamePid, Rest, Running, Pending ++ [GamePid]}
    end.

update_top([], Top) -> Top;
update_top([{User, Score} | Rest], Top) ->
    NewTop = lists:keystore(User, 1, Top, {User, Score}),
    update_top(Rest, NewTop).
    
enqueue(Queue, Item) -> Queue ++ [Item].

dequeue(Queue, N) ->
    Players = lists:sublist(Queue, N),
    Rest    = lists:nthtail(min(N, length(Queue)), Queue),
    {Rest, Players}.

queue_length(Queue) -> length(Queue).

remove_from_queue(Queue, Username) ->
    [P || P = {U, _} <- Queue, U =/= Username].