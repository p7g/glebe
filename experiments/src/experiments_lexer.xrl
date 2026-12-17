%% Tokens for every syntax variant of the language. Keywords that only one
%% block style uses (do, end, def, elsif) are lexed as keywords here and
%% turned back into identifiers by Experiments.Syntax.Layout for the other style.
%% Characters the language doesn't use become `illegal` tokens, so the parser
%% reports them where they occur instead of the lexer stopping early.
%% Comments are tokens, so Experiments.Syntax.Forms can record which marker was
%% used; Experiments.Syntax.Layout removes them.

Definitions.

D  = [0-9]
I  = [a-zA-Z_][a-zA-Z0-9_]*[?!]?
WS = [\s\t\r]

Rules.

{D}+\.{D}+([eE][+-]?{D}+)? : {token, {float, TokenLine, list_to_float(TokenChars)}}.
{D}+                       : {token, {int, TokenLine, list_to_integer(TokenChars)}}.
"([^"\\]|\\.)*"            : {token, {string, TokenLine, unescape(lists:sublist(TokenChars, 2, TokenLen - 2))}}.
:{I}                       : {token, {symbol, TokenLine, list_to_binary(tl(TokenChars))}}.
{I}                        : {token, word(TokenChars, TokenLine)}.

//[^\n]* : {token, {comment, TokenLine, {<<"//">>, comment_text(tl(tl(TokenChars)))}}}.
#[^\n]*  : {token, {comment, TokenLine, {<<"#">>, comment_text(tl(TokenChars))}}}.
\n       : {token, {nl, TokenLine}}.
{WS}+    : skip_token.

\.\.= : {token, {'..=', TokenLine}}.
\.\.  : {token, {'..', TokenLine}}.
==    : {token, {'==', TokenLine}}.
!=    : {token, {'!=', TokenLine}}.
<=    : {token, {'<=', TokenLine}}.
>=    : {token, {'>=', TokenLine}}.
&&    : {token, {'&&', TokenLine}}.
\|\|  : {token, {'||', TokenLine}}.
\|>   : {token, {'|>', TokenLine}}.
=>    : {token, {'=>', TokenLine}}.
->    : {token, {'->', TokenLine}}.
\+=   : {token, {'+=', TokenLine}}.
-=    : {token, {'-=', TokenLine}}.
\*=   : {token, {'*=', TokenLine}}.
/=    : {token, {'/=', TokenLine}}.
\%\{   : {token, {'%{', TokenLine}}.

[(){}\[\],.:;=<>+\-*/%!|&@?] : {token, {list_to_atom(TokenChars), TokenLine}}.

. : {token, {illegal, TokenLine, list_to_binary(TokenChars)}}.

Erlang code.

-define(KEYWORDS, [
    "let", "fn", "def", "actor", "on", "if", "else", "elsif", "while", "for",
    "in", "return", "break", "continue", "raise", "try", "catch", "finally",
    "import", "as", "true", "false", "nil", "and", "or", "not", "is", "do", "end"
]).

word(Chars, Line) ->
    case lists:member(Chars, ?KEYWORDS) of
        true -> {list_to_atom(Chars), Line};
        false -> {ident, Line, list_to_binary(Chars)}
    end.

comment_text([$\s | Chars]) -> unicode:characters_to_binary(Chars);
comment_text(Chars) -> unicode:characters_to_binary(Chars).

unescape(Chars) -> unicode:characters_to_binary(unescape(Chars, [])).

unescape([], Acc) -> lists:reverse(Acc);
unescape([$\\, $n | Rest], Acc) -> unescape(Rest, [$\n | Acc]);
unescape([$\\, $t | Rest], Acc) -> unescape(Rest, [$\t | Acc]);
unescape([$\\, $" | Rest], Acc) -> unescape(Rest, [$" | Acc]);
unescape([$\\, $\\ | Rest], Acc) -> unescape(Rest, [$\\ | Acc]);
unescape([C | Rest], Acc) -> unescape(Rest, [C | Acc]).
