-module(game_loop).
-export([start/2]).

-define(WIDTH,  800).
-define(HEIGHT, 600).
-define(TICK_MS, 50).          %% 20 fps
-define(GAME_DURATION, 120000). %% 2 minutes in ms
-define(FRICTION, 0.90).
-define(MIN_MASS, 200.0).       %% radius ≈ 8 px
-define(INITIAL_MASS, 1250.0).  %% radius ≈ 20 px
-define(TORQUE, 1875.0).
-define(FORCE,  12500.0).
-define(NUM_EDIBLE,  10).
-define(NUM_POISON,  5).

%% Initialises game state from the player list and enters the pre-start wait phase.
%% Input:  Players :: [{Username :: string(), Pid :: pid()}], ManagerPid :: pid()
%% Output: does not return (enters wait_for_start/3)
start(Players, ManagerPid) ->
    State = init_state(Players),
    wait_for_start(State, ManagerPid, []).

%% Waits for the game_manager to send 'start'. Workers connecting during this phase
%% are queued and notified together once start arrives.
%% Input:  State :: map(), ManagerPid :: pid(), Waiting :: [pid()]
%% Output: does not return (transitions to tick_loop/2 on start)
wait_for_start(State, ManagerPid, Waiting) ->
    receive
        {wait_start, From} ->
            From ! {game_manager, game_created_waiting},
            wait_for_start(State, ManagerPid, [From | Waiting]);

        start ->
            Players = maps:get(players, State),
            N = length(Players),
            [From ! {game_manager, game_start, N, Players} || From <- Waiting],
            timer:send_after(?GAME_DURATION, self(), game_time_up),
            tick_loop(State, ManagerPid);

        {leave, _} ->
            wait_for_start(State, ManagerPid, Waiting)
    end.

%% Player: #{username, pid, x, y, vx, vy, angle, mass, score, keys}
%% Object: #{id, type (edible|poison), x, y, radius}

%% Builds the initial game state map from the player list, generating player and object entries.
%% Input:  Players :: [{Username :: string(), Pid :: pid()}]
%% Output: State :: #{players => [map()], objects => [map()]}
init_state(Players) ->
    PlayerStates = [init_player(Username, Pid) || {Username, Pid} <- Players],
    Objects = init_objects(),
    #{players => PlayerStates, objects => Objects}.

%% Creates a player map with random spawn position and angle, zero velocity, initial mass.
%% Input:  Username :: string(), Pid :: pid()
%% Output: Player :: #{username, pid, x, y, vx, vy, angle, mass, score, keys}
init_player(Username, Pid) ->
    #{
        username => Username,
        pid      => Pid,
        x        => float(rand:uniform(?WIDTH)),
        y        => float(rand:uniform(?HEIGHT)),
        vx       => 0.0,
        vy       => 0.0,
        angle    => rand:uniform() * 2 * math:pi(),
        mass     => ?INITIAL_MASS,
        score    => 0,
        keys     => #{left => false, right => false, forward => false}
    }.

%% Generates the initial list of edible and poison objects spread across the map,
%% ensuring no two objects overlap at spawn time.
%% Input:  none
%% Output: Objects :: [map()]
init_objects() ->
    Edible = lists:foldl(fun(I, Acc) ->
        [make_object_no_overlap(edible, I, Acc) | Acc]
    end, [], lists:seq(1, ?NUM_EDIBLE)),
    All = lists:foldl(fun(I, Acc) ->
        [make_object_no_overlap(poison, ?NUM_EDIBLE + I, Acc) | Acc]
    end, Edible, lists:seq(1, ?NUM_POISON)),
    All.

%% Creates a single game object of the given type with a random position and radius.
%% Input:  Type :: edible | poison, Id :: integer()
%% Output: Object :: #{id, type, x, y, radius}
make_object(Type, Id) ->
    Radius = case Type of
        edible -> 5.0 + rand:uniform() * 20.0;  %% 5–30 px, spans initial player radius (~20)
        poison -> 3.0 + rand:uniform() * 10.0    %% 3–10 px
    end,
    #{
        id     => Id,
        type   => Type,
        x      => Radius + (rand:uniform() * (?WIDTH - 2 * Radius)),
        y      => Radius + (rand:uniform() * (?HEIGHT - 2 * Radius)),
        radius => Radius
    }.

%% Creates an object that does not overlap any object in Existing.
%% Retries up to 20 times; on exhaustion keeps the last candidate.
%% Input:  Type :: edible | poison, Id :: integer(), Existing :: [map()]
%% Output: Object :: #{id, type, x, y, radius}
make_object_no_overlap(Type, Id, Existing) ->
    make_object_no_overlap(Type, Id, Existing, 20).

make_object_no_overlap(Type, Id, _Existing, 0) ->
    make_object(Type, Id);
make_object_no_overlap(Type, Id, Existing, Tries) ->
    Obj = make_object(Type, Id),
    Overlaps = lists:any(fun(Other) ->
        Dist = distance(maps:get(x, Obj),   maps:get(y, Obj),
                        maps:get(x, Other), maps:get(y, Other)),
        Dist < maps:get(radius, Obj) + maps:get(radius, Other)
    end, Existing),
    case Overlaps of
        false -> Obj;
        true  -> make_object_no_overlap(Type, Id, Existing, Tries - 1)
    end.

%% Main event loop: waits up to TICK_MS ms for messages, then advances physics and
%% broadcasts state. Handles game_time_up, late worker joins, player input, and leaves.
%% Input:  State :: map(), ManagerPid :: pid()
%% Output: does not return (loops until game ends)
tick_loop(State, ManagerPid) ->
    erlang:send_after(?TICK_MS, self(), tick),
    tick_loop_wait(State, ManagerPid).

tick_loop_wait(State, ManagerPid) ->
    receive
        tick ->
            NewState = tick(State),
            broadcast_state(NewState),
            tick_loop(NewState, ManagerPid);

        game_time_up ->
            end_game(State, ManagerPid);

        {wait_start, From} ->
            Players = maps:get(players, State),
            From ! {game_manager, game_start, length(Players), Players},
            tick_loop_wait(State, ManagerPid);

        {input, Username, Key, Action} ->
            NewState = handle_input(State, Username, Key, Action),
            tick_loop_wait(NewState, ManagerPid);

        {leave, Username} ->
            Players = maps:get(players, State),
            NewPlayers = lists:filter(fun(P) -> maps:get(username, P) =/= Username end, Players),
            case NewPlayers of
                [] ->
                    ManagerPid ! {game_finished, []};
                _ ->
                    Remaining = [maps:get(pid, P) || P <- NewPlayers],
                    [Pid ! {game_manager, game_over} || Pid <- Remaining],
                    ManagerPid ! {game_finished, []}
            end;

        game_over ->
            Players = maps:get(players, State),
            [maps:get(pid, P) ! {game_manager, game_over} || P <- Players],
            ManagerPid ! {game_finished, []}
    end.

%% Advances the game by one tick: applies forces, moves players, resolves collisions
%% with objects and other players, and ensures a minimum edible object count.
%% Input:  State :: #{players => [map()], objects => [map()]}
%% Output: NewState :: #{players => [map()], objects => [map()]}
tick(State) ->
    Players = maps:get(players, State),
    Objects = maps:get(objects, State),
    %% 1. apply input forces
    Players1 = [apply_forces(P) || P <- Players],
    %% 2. move players
    Players2 = [move_player(P) || P <- Players1],
    %% 3. collisions with objects
    {Players3, Objects1} = handle_object_collisions(Players2, Objects),
    %% 4. collisions between players
    {Players4, Objects2} = handle_player_collisions(Players3, Objects1),
    %% 5. ensure minimum edible object
    Objects3 = ensure_min_edible(Players4, Objects2),
    State#{players := Players4, objects := Objects3}.

%% Applies angular and linear acceleration from held keys, then damps velocity with friction.
%% Input:  Player :: #{keys, mass, angle, vx, vy, ...}
%% Output: Player :: #{angle, vx, vy updated}
apply_forces(Player) ->
    Keys  = maps:get(keys, Player),
    Mass  = maps:get(mass, Player),
    Angle = maps:get(angle, Player),
    Vx    = maps:get(vx, Player),
    Vy    = maps:get(vy, Player),

    %% angular acceleration
    AngularAcc = ?TORQUE / Mass,
    NewAngle = case {maps:get(left, Keys), maps:get(right, Keys)} of
        {true, false} -> Angle - AngularAcc * (?TICK_MS / 1000.0);
        {false, true} -> Angle + AngularAcc * (?TICK_MS / 1000.0);
        _             -> Angle
    end,

    %% linear acceleration
    LinearAcc = ?FORCE / Mass,
    {NewVx, NewVy} = case maps:get(forward, Keys) of
        true ->
            Dt = ?TICK_MS / 1000.0,
            {Vx + math:cos(NewAngle) * LinearAcc * Dt,
             Vy + math:sin(NewAngle) * LinearAcc * Dt};
        false ->
            {Vx, Vy}
    end,

    %% friction
    Player#{
        angle := NewAngle,
        vx    := NewVx * ?FRICTION,
        vy    := NewVy * ?FRICTION
    }.

%% Integrates velocity into position and clamps the player to the map boundaries,
%% zeroing the perpendicular velocity component on wall contact.
%% Input:  Player :: #{x, y, vx, vy, mass, ...}
%% Output: Player :: #{x, y, vx, vy updated}
move_player(Player) ->
    X  = maps:get(x, Player),
    Y  = maps:get(y, Player),
    Vx = maps:get(vx, Player),
    Vy = maps:get(vy, Player),
    Mass = maps:get(mass, Player),
    Radius = radius(Mass),

    NewX = X + Vx,
    NewY = Y + Vy,

    %% clamp to bounds, preserve tangential velocity
    {ClampedX, NewVx} = clamp(NewX, Radius, ?WIDTH - Radius, Vx),
    {ClampedY, NewVy} = clamp(NewY, Radius, ?HEIGHT - Radius, Vy),

    Player#{x := ClampedX, y := ClampedY, vx := NewVx, vy := NewVy}.

%% Clamps Val to [Min, Max]. Returns zero velocity when a boundary is hit.
%% Input:  Val :: float(), Min :: float(), Max :: float(), V :: float()
%% Output: {ClampedVal :: float(), NewV :: float()}
clamp(Val, Min, _Max, _V) when Val < Min -> {Min, 0.0};
clamp(Val, _Min, Max, _V) when Val > Max -> {Max, 0.0};
clamp(Val, _Min, _Max, V) -> {Val, V}.

%% Iterates over every player and resolves its collisions with the object list.
%% Input:  Players :: [map()], Objects :: [map()]
%% Output: {UpdatedPlayers :: [map()], UpdatedObjects :: [map()]}
handle_object_collisions(Players, Objects) ->
    lists:foldl(fun(Player, {Ps, Objs}) ->
        {NewPlayer, NewObjs} = check_player_objects(Player, Objs),
        NewPs = lists:map(fun(P) ->
            case maps:get(username, P) =:= maps:get(username, NewPlayer) of
                true  -> NewPlayer;
                false -> P
            end
        end, Ps),
        {NewPs, NewObjs}
    end, {Players, Objects}, Players).

%% Checks one player against each object: poison reduces mass and removes the object;
%% edible adds area-mass and respawns the object at a new position.
%% Input:  Player :: map(), Objects :: [map()]
%% Output: {UpdatedPlayer :: map(), RemainingObjects :: [map()]}
check_player_objects(Player, Objects) ->
    lists:foldl(fun(Obj, {P, Objs}) ->
        case object_collision(P, Obj) of
            none    -> {P, [Obj | Objs]};
            poison  ->
                ObjMass = maps:get(radius, Obj) * maps:get(radius, Obj) * math:pi(),
                Mass = max(?MIN_MASS, maps:get(mass, P) - ObjMass),
                NewObj = make_object_no_overlap(poison, maps:get(id, Obj), Objs),  %% respawn
                {P#{mass := Mass}, [NewObj | Objs]};
            capture ->
                Mass = maps:get(mass, P) + maps:get(radius, Obj) * maps:get(radius, Obj) * math:pi(),
                NewObj = make_object_no_overlap(edible, maps:get(id, Obj), Objs),  %% respawn sem overlap
                {P#{mass := Mass}, [NewObj | Objs]}
        end
    end, {Player, []}, Objects).

%% Determines the collision outcome between a player and a single object.
%% Poison triggers on any overlap; edible triggers only when fully inside the player.
%% Input:  Player :: map(), Obj :: #{type, x, y, radius, ...}
%% Output: poison | capture | none
object_collision(Player, Obj) ->
    Px = maps:get(x, Player), Py = maps:get(y, Player),
    Ox = maps:get(x, Obj),    Oy = maps:get(y, Obj),
    Pr = radius(maps:get(mass, Player)),
    Or = maps:get(radius, Obj),
    Dist = distance(Px, Py, Ox, Oy),
    Type = maps:get(type, Obj),
    if
        Type =:= poison, Dist < Pr + Or -> poison;        %% any overlap = penalty
        Type =:= edible, Dist + Or < Pr -> capture;       %% full overlap = capture
        true -> none
    end.

%% Entry point: sets up the full player list as reference and starts pairwise checking.
%% Input:  Players :: [map()], Objects :: [map()]
%% Output: {UpdatedPlayers :: [map()], UpdatedObjects :: [map()]}
handle_player_collisions(Players, Objects) ->
    handle_player_collisions(Players, Players, Objects).

%% Base case: no more players to process.
%% Input:  [], _All :: [map()], Objects :: [map()]
%% Output: {[], Objects}
handle_player_collisions([], _All, Objects) -> {[], Objects};

%% Recursive case: resolves collisions for the head player against the tail, then recurses.
%% Input:  [P | Rest] :: [map()], All :: [map()], Objects :: [map()]
%% Output: {UpdatedPlayers :: [map()], UpdatedObjects :: [map()]}
handle_player_collisions([P | Rest], All, Objects) ->
    {NewP, NewRest, NewObjects} = check_against_others(P, Rest, All, Objects),
    {RestResult, FinalObjects} = handle_player_collisions(NewRest, All, NewObjects),
    {[NewP | RestResult], FinalObjects}.

%% Checks one player against each remaining player; updates both on capture.
%% Tests both directions (P captures Other, or Other captures P) so that the
%% result does not depend on the order players appear in the list.
%% Input:  Player :: map(), Others :: [map()], _All :: [map()], Objects :: [map()]
%% Output: {UpdatedPlayer :: map(), UpdatedOthers :: [map()], UpdatedObjects :: [map()]}
check_against_others(Player, Others, _All, Objects) ->
    lists:foldl(fun(Other, {P, Os, Objs}) ->
        case player_capture(P, Other) of
            {captures, NewP, NewOther} ->
                NewOs = lists:map(fun(O) ->
                    case maps:get(username, O) =:= maps:get(username, NewOther) of
                        true  -> NewOther;
                        false -> O
                    end
                end, Os),
                {NewP, NewOs, Objs};
            none ->
                case player_capture(Other, P) of
                    {captures, NewOther, NewP} ->
                        NewOs = lists:map(fun(O) ->
                            case maps:get(username, O) =:= maps:get(username, NewOther) of
                                true  -> NewOther;
                                false -> O
                            end
                        end, Os),
                        {NewP, NewOs, Objs};
                    none ->
                        {P, Os, Objs}
                end
        end
    end, {Player, Others, Objects}, Others).

%% Returns a capture result if P1 fully contains P2 (R1 > R2 and Dist + R2 < R1).
%% The larger player gains mass/score; the smaller respawns with reduced mass.
%% Input:  P1 :: map(), P2 :: map()
%% Output: {captures, NewP1 :: map(), NewP2 :: map()} | none
player_capture(P1, P2) ->
    X1 = maps:get(x, P1), Y1 = maps:get(y, P1), R1 = radius(maps:get(mass, P1)),
    X2 = maps:get(x, P2), Y2 = maps:get(y, P2), R2 = radius(maps:get(mass, P2)),
    Dist = distance(X1, Y1, X2, Y2),
    if
        R1 > R2, Dist + R2 < R1 ->
            %% P2's centre is inside P1 — P1 captures P2
            GainMass = maps:get(mass, P2) / 4.0,
            NewP1 = P1#{
                mass  := maps:get(mass, P1) + GainMass,
                score := maps:get(score, P1) + 1
            },
            NewP2 = P2#{
                mass := max(?MIN_MASS, maps:get(mass, P2) - GainMass),
                x    := float(rand:uniform(?WIDTH)),
                y    := float(rand:uniform(?HEIGHT))
            },
            {captures, NewP1, NewP2};
        true -> none
    end.

%% Guarantees at least one edible object smaller than the smallest player exists,
%% spawning a new one if none is found.
%% Input:  Players :: [map()], Objects :: [map()]
%% Output: Objects :: [map()]
ensure_min_edible(Players, Objects) ->
    MinPlayerRadius = lists:min([radius(maps:get(mass, P)) || P <- Players]),
    HasSmaller = lists:any(fun(O) ->
        maps:get(type, O) =:= edible andalso maps:get(radius, O) < MinPlayerRadius
    end, Objects),
    case HasSmaller of
        true  -> Objects;
        false ->
            NewObj = (make_object(edible, erlang:unique_integer([positive])))#{
                radius => MinPlayerRadius * 0.5
            },
            [NewObj | Objects]
    end.

%% Updates the key state for the named player (press sets true, release sets false).
%% Input:  State :: map(), Username :: string(), Key :: atom(), Action :: press | release
%% Output: NewState :: map()
handle_input(State, Username, Key, Action) ->
    Players = maps:get(players, State),
    NewPlayers =
        lists:map(fun(P) ->
            case maps:get(username, P) of
                Username ->
                    Keys = maps:get(keys, P),
                    NewKeys =
                        case Action of
                            press ->
                                Keys#{Key => true};
                            release ->
                                Keys#{Key => false}
                        end,
                    P#{keys := NewKeys};
                _ ->
                    P
            end
        end, Players),
    State#{players := NewPlayers}.

%% Encodes the current state and sends a {game_state, Msg} message to every player's pid.
%% Input:  State :: #{players => [map()], objects => [map()]}
%% Output: ok
broadcast_state(State) ->
    Players = maps:get(players, State),
    Objects = maps:get(objects, State),
    Msg = encode_state(Players, Objects),
    [maps:get(pid, P) ! {game_state, Msg} || P <- Players].

%% Serialises players and objects into a single string:
%% "P:user:x:y:vx:vy:angle:mass:score;...|O:id:type:x:y:radius;..."
%% Input:  Players :: [map()], Objects :: [map()]
%% Output: Msg :: string()
encode_state(Players, Objects) ->
    PlayerStr = string:join(
        [io_lib:format("P:~s:~.1f:~.1f:~.1f:~.1f:~.1f:~.1f:~p",
            [maps:get(username, P),
             maps:get(x, P), maps:get(y, P),
             maps:get(vx, P), maps:get(vy, P),
             maps:get(angle, P),
             maps:get(mass, P),
             maps:get(score, P)])
        || P <- Players], ";"),
    ObjectStr = string:join(
        [io_lib:format("O:~p:~s:~.1f:~.1f:~.1f",
            [maps:get(id, O),
             atom_to_list(maps:get(type, O)),
             maps:get(x, O), maps:get(y, O),
             maps:get(radius, O)])
        || O <- Objects], ";"),
    PlayerStr ++ "|" ++ ObjectStr.

%% Determines the winner(s), notifies all players of game_over, and reports the result
%% to the game_manager. Ties are reported as empty scores per spec.
%% Input:  State :: map(), ManagerPid :: pid()
%% Output: ok
end_game(State, ManagerPid) ->
    Players = maps:get(players, State),
    Scores = [{maps:get(username, P), maps:get(score, P)} || P <- Players],
    MaxScore = lists:max([S || {_, S} <- Scores]),
    Winners = [U || {U, S} <- Scores, S =:= MaxScore],
    SortedScores = lists:sort(fun({_, S1}, {_, S2}) -> S1 >= S2 end, Scores),
    [maps:get(pid, P) ! {game_manager, game_over, SortedScores} || P <- Players],
    case Winners of
        [Winner] ->
            ManagerPid ! {game_finished, [{Winner, MaxScore}]};
        _ ->
            %% tie — ignored for top scores per spec
            ManagerPid ! {game_finished, []}
    end.

%% Computes the display radius of a player from its mass (area = mass).
%% Input:  Mass :: float()
%% Output: Radius :: float()
radius(Mass) -> math:sqrt(Mass / math:pi()).

%% Computes the Euclidean distance between two points.
%% Input:  X1 :: float(), Y1 :: float(), X2 :: float(), Y2 :: float()
%% Output: Distance :: float()
distance(X1, Y1, X2, Y2) ->
    math:sqrt((X2-X1)*(X2-X1) + (Y2-Y1)*(Y2-Y1)).