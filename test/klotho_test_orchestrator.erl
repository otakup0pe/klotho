-module(klotho_test_orchestrator).
-behaviour(erl_llm_orchestrator).

-export([chat/2]).

chat(Messages, Opts) ->
    maps:get(test_pid, Opts) ! {orchestrator_called, Messages, Opts},
    Message = erl_llm:new_message(#{
        role => assistant,
        content => <<"configured">>
    }),
    Output = erl_llm:new_output(#{
        message => Message,
        finish_reason => stop
    }),
    {ok, erl_llm:new_response(#{outputs => [Output]})}.
