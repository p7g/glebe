%% Tokens of Glebe. Glebe.Syntax.Layout decides which newlines end a
%% statement and splits `name:` in map literals; the grammar is in
%% glebe_parser.yrl.
%%
%% Each token's location is {Line, Column}, both counted from 1, with a
%% column per character.
%%
%% Characters Glebe doesn't use become `illegal` tokens, so the parser
%% reports them where they occur instead of the lexer stopping early.
%%
%% `"""` starts a string that runs to the next `"""`, across lines, with no
%% escapes. Two mistakes get tokens of their own, so Glebe.Syntax can
%% explain them: `unclosed` for one that never ends, and `extra_quote`, with
%% the string's text, for one whose closing quotes a fourth quote follows.
%%
%% A line comment that starts with exactly three slashes is a `doc` token.
%% Glebe.Syntax attaches doc tokens to the definition that follows them
%% and removes them before parsing; a line of four or more slashes is a
%% plain comment.

Definitions.

D  = [0-9]
I  = [a-zA-Z_][a-zA-Z0-9_]*
WS = [\s\t\r]
% A triple-quoted string up to its closing quotes.
T  = """([^"]|"[^"]|""[^"])*

Rules.

{D}[0-9_]*\.{D}[0-9_]*([eE][+-]?{D}+)? : {token, {float, TokenLoc, to_float(TokenChars)}}.
{D}[0-9_]*                             : {token, {int, TokenLoc, to_integer(TokenChars)}}.
"([^"\\\n]|\\.)*"                      : string(TokenChars, TokenLen, TokenLoc).
{T}"""                                 : {token, {string, TokenLoc, triple(TokenChars, TokenLen - 6)}}.
{T}""""                                : {token, {extra_quote, TokenLoc, triple(TokenChars, TokenLen - 7)}}.
{T}"?"?                                : {token, {unclosed, TokenLoc}}.
:{I}                                   : {token, {symbol, TokenLoc, list_to_binary(tl(TokenChars))}}.
{I}                                    : {token, word(TokenChars, TokenLoc)}.

///([^/\n][^\n]*)? : {token, {doc, TokenLoc, unicode:characters_to_binary(TokenChars)}}.
//[^\n]*            : skip_token.
\n       : {token, {nl, TokenLoc}}.
{WS}+    : skip_token.

\.\.= : {token, {'..=', TokenLoc}}.
\.\.  : {token, {'..', TokenLoc}}.
==    : {token, {'==', TokenLoc}}.
!=    : {token, {'!=', TokenLoc}}.
<=    : {token, {'<=', TokenLoc}}.
>=    : {token, {'>=', TokenLoc}}.
&&    : {token, {'&&', TokenLoc}}.
\|\|  : {token, {'||', TokenLoc}}.
=>    : {token, {'=>', TokenLoc}}.
\+=   : {token, {'+=', TokenLoc}}.
-=    : {token, {'-=', TokenLoc}}.
\*=   : {token, {'*=', TokenLoc}}.
/=    : {token, {'/=', TokenLoc}}.

[(){}\[\],.:;=<>+\-*/%!] : {token, {list_to_atom(TokenChars), TokenLoc}}.

. : {token, {illegal, TokenLoc, unicode:characters_to_binary(TokenChars)}}.

Erlang code.

-define(KEYWORDS, [
    "let", "fn", "actor", "on", "if", "else", "while", "for", "in", "return",
    "break", "continue", "raise", "try", "catch", "finally", "import", "as",
    "true", "false", "nil", "is", "this"
]).

word(Chars, Loc) ->
    case lists:member(Chars, ?KEYWORDS) of
        true -> {list_to_atom(Chars), Loc};
        false -> {ident, Loc, list_to_binary(Chars)}
    end.

to_integer(Chars) -> list_to_integer([C || C <- Chars, C =/= $_]).

to_float(Chars) ->
    Digits = [C || C <- Chars, C =/= $_],
    %% Erlang's list_to_float needs a fraction before an exponent, which the
    %% rule above guarantees.
    list_to_float(Digits).

%% Returns the string token, or an `illegal` token naming the first escape
%% Glebe doesn't define.
string(Chars, Len, Loc) ->
    case unescape(lists:sublist(Chars, 2, Len - 2), []) of
        {ok, Text} -> {token, {string, Loc, Text}};
        {error, Escape} -> {token, {illegal, Loc, unicode:characters_to_binary([$\\, Escape])}}
    end.

%% Returns the `Len` characters after the opening quotes of a triple-quoted
%% string.
triple(Chars, Len) -> unicode:characters_to_binary(lists:sublist(Chars, 4, Len)).

unescape([], Acc) -> {ok, unicode:characters_to_binary(lists:reverse(Acc))};
unescape([$\\, $n | Rest], Acc) -> unescape(Rest, [$\n | Acc]);
unescape([$\\, $t | Rest], Acc) -> unescape(Rest, [$\t | Acc]);
unescape([$\\, $r | Rest], Acc) -> unescape(Rest, [$\r | Acc]);
unescape([$\\, $" | Rest], Acc) -> unescape(Rest, [$" | Acc]);
unescape([$\\, $\\ | Rest], Acc) -> unescape(Rest, [$\\ | Acc]);
unescape([$\\, C | _], _Acc) -> {error, C};
unescape([C | Rest], Acc) -> unescape(Rest, [C | Acc]).
