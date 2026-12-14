-ifndef(KLOTHO_HRL).
-define(KLOTHO_HRL, true).

%% Default limits
-define(DEFAULT_MAX_STEPS, 15).
-define(DEFAULT_MAX_TURNS, 15).
-define(DEFAULT_MAX_WALL_CLOCK_MS, 120000).
-define(DEFAULT_TOOL_TIMEOUT_MS, 30000).

%% Tool definition -- the shape consumers provide to klotho.
%%
%% `input_schema' is a JSON Schema map shared by LLM and MCP tool
%% adapters.
-record(klotho_tool, {
    name         :: binary(),
    description  :: binary(),
    input_schema :: map(),        %% JSON Schema
    handler      :: fun((Args :: map()) -> {ok, iodata()} | {error, term()})
                  | {module(), atom()}
}).

-record(klotho_step, {
    step_number  :: pos_integer(),
    turn_number  :: pos_integer(),
    tool_calls   :: [erl_llm:tool_call()],
    tool_results :: [erl_llm:message()],
    duration_ms  :: non_neg_integer()
}).

-record(klotho_result, {
    status       :: ok | max_steps | timeout | error,
    message      :: binary() | undefined,   %% final assistant content
    steps        :: [#klotho_step{}],
    total_steps  :: non_neg_integer(),
    turn_number  :: pos_integer() | undefined,
    elapsed_ms   :: non_neg_integer(),
    error        :: term() | undefined,
    %% The upstream LLM finish reason, or undefined when no LLM
    %% response produced the result.
    finish_reason :: erl_llm:finish_reason()
}).

-endif.
