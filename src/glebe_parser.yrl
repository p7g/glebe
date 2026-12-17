%% Grammar of Glebe. Expression rules are layered by precedence, lowest
%% first, so the grammar needs no precedence declarations. Glebe.Syntax
%% documents the tree it builds.
%%
%% The grammar accepts any statement anywhere a block allows one, and
%% Glebe.Check reports what the language rules out in each place (a `let`
%% at module level that isn't a constant, a `fn` inside a function). An
%% actor's body is the exception: it has its own members, so `version`
%% and `migrate` need no keywords.

Nonterminals
body stmts stmt sep block else_part catch_part finally_part
names params params1 args exprs entries entry members member
expr or_expr and_expr cmp_expr range_expr add_expr mul_expr unary_expr
postfix primary cmp_op add_op mul_op assign_op.

Terminals
int float string symbol ident
'let' 'fn' 'actor' 'on' 'if' 'else' 'while' 'for' 'in' 'return' 'break'
'continue' 'raise' 'try' 'catch' 'finally' 'import' 'as' 'true' 'false' 'nil'
'is' 'this'
'(' ')' '[' ']' '{' '}' ',' '.' ':' ';' '=' '+=' '-=' '*=' '/='
'==' '!=' '<' '<=' '>' '>=' '+' '-' '*' '/' '%' '!' '&&' '||' '=>' '..' '..='
nl.

Rootsymbol body.

body -> '$empty' : [].
body -> stmts : '$1'.

stmts -> stmt : ['$1'].
stmts -> stmt sep : ['$1'].
stmts -> stmt sep stmts : ['$1' | '$3'].

sep -> nl : nil.
sep -> ';' : nil.

block -> '{' '}' : [].
block -> '{' stmts '}' : '$2'.

stmt -> 'let' names '=' expr : {'let', pos('$1'), '$2', '$4'}.
stmt -> expr assign_op expr : assign('$2', '$1', '$3').
stmt -> expr : '$1'.
stmt -> 'if' expr block else_part :
    {Clauses, Else} = '$4',
    {'if', pos('$1'), [{'$2', '$3'} | Clauses], Else}.
stmt -> 'while' expr block : {while, pos('$1'), '$2', '$3'}.
stmt -> 'for' names 'in' expr block : {for, pos('$1'), '$2', '$4', '$5'}.
stmt -> 'return' : {return, pos('$1'), nil}.
stmt -> 'return' expr : {return, pos('$1'), '$2'}.
stmt -> 'break' : {break, pos('$1')}.
stmt -> 'continue' : {continue, pos('$1')}.
stmt -> 'raise' expr : {raise, pos('$1'), '$2'}.
stmt -> 'try' block catch_part finally_part :
    {Var, Handler} = '$3',
    try_stmt(pos('$1'), '$2', Var, Handler, '$4').
stmt -> 'fn' ident '(' params ')' block : {fn_def, pos('$1'), value('$2'), '$4', '$6'}.
stmt -> 'actor' ident '{' '}' : actor(pos('$1'), value('$2'), []).
stmt -> 'actor' ident '{' members '}' : actor(pos('$1'), value('$2'), '$4').
stmt -> 'import' string : {import, pos('$1'), value('$2'), nil}.
stmt -> 'import' string 'as' ident : {import, pos('$1'), value('$2'), value('$4')}.

members -> member : ['$1'].
members -> member sep : ['$1'].
members -> member sep members : ['$1' | '$3'].

member -> ident '=' expr : {field, pos('$1'), value('$1'), '$3'}.
member -> 'let' names '=' expr :
    return_error(pos('$1'), "declare a field as `name = value`, without `let`").
member -> ident int : version('$1', '$2').
member -> ident '(' int ',' ident ',' ident ')' block :
    migrate('$1', value('$3'), value('$5'), value('$7'), '$9').
member -> 'fn' ident '(' params ')' block : {fn_def, pos('$1'), value('$2'), '$4', '$6'}.
member -> 'on' ident '(' params ')' block : {on, pos('$1'), value('$2'), '$4', '$6'}.

else_part -> '$empty' : {[], nil}.
else_part -> 'else' block : {[], '$2'}.
else_part -> 'else' 'if' expr block else_part :
    {Clauses, Else} = '$5',
    {[{'$3', '$4'} | Clauses], Else}.

catch_part -> '$empty' : {nil, nil}.
catch_part -> 'catch' ident block : {value('$2'), '$3'}.
catch_part -> 'catch' block : {nil, '$2'}.

finally_part -> '$empty' : nil.
finally_part -> 'finally' block : '$2'.

names -> ident : [value('$1')].
names -> ident ',' names : [value('$1') | '$3'].

params -> '$empty' : [].
params -> params1 : '$1'.
params1 -> ident : [value('$1')].
params1 -> ident ',' : [value('$1')].
params1 -> ident ',' params1 : [value('$1') | '$3'].

args -> '$empty' : [].
args -> exprs : '$1'.

exprs -> expr : ['$1'].
exprs -> expr ',' : ['$1'].
exprs -> expr ',' exprs : ['$1' | '$3'].

entries -> entry : ['$1'].
entries -> entry ',' : ['$1'].
entries -> entry ',' entries : ['$1' | '$3'].

entry -> expr ':' expr : {'$1', '$3'}.

expr -> 'fn' '(' params ')' '=>' expr :
    {fn, pos('$1'), '$3', [{return, pos('$5'), '$6'}]}.
expr -> or_expr : '$1'.

or_expr -> or_expr '||' and_expr : binop('$2', '$1', '$3').
or_expr -> and_expr : '$1'.

and_expr -> and_expr '&&' cmp_expr : binop('$2', '$1', '$3').
and_expr -> cmp_expr : '$1'.

cmp_expr -> range_expr cmp_op range_expr : binop('$2', '$1', '$3').
cmp_expr -> range_expr : '$1'.

range_expr -> add_expr '..' add_expr : {range, pos('$2'), '$1', '$3', false}.
range_expr -> add_expr '..=' add_expr : {range, pos('$2'), '$1', '$3', true}.
range_expr -> add_expr : '$1'.

add_expr -> add_expr add_op mul_expr : binop('$2', '$1', '$3').
add_expr -> mul_expr : '$1'.

mul_expr -> mul_expr mul_op unary_expr : binop('$2', '$1', '$3').
mul_expr -> unary_expr : '$1'.

unary_expr -> '-' unary_expr : {unop, pos('$1'), '-', '$2'}.
unary_expr -> '!' unary_expr : {unop, pos('$1'), '!', '$2'}.
unary_expr -> postfix : '$1'.

postfix -> primary : '$1'.
postfix -> postfix '(' args ')' : {call, pos('$2'), '$1', '$3'}.
postfix -> postfix '.' ident : dot('$1', value('$3'), pos('$2')).
postfix -> postfix '[' expr ']' : {index, pos('$2'), '$1', '$3'}.

primary -> int : {lit, pos('$1'), value('$1')}.
primary -> float : {lit, pos('$1'), value('$1')}.
primary -> string : {lit, pos('$1'), value('$1')}.
primary -> 'true' : {lit, pos('$1'), true}.
primary -> 'false' : {lit, pos('$1'), false}.
primary -> 'nil' : {lit, pos('$1'), nil}.
primary -> symbol : {sym, pos('$1'), value('$1')}.
primary -> ident : {var, pos('$1'), value('$1')}.
primary -> 'this' : {this, pos('$1')}.
primary -> '(' expr ')' : '$2'.
primary -> '(' ')' : {tuple, pos('$1'), []}.
primary -> '(' expr ',' ')' : {tuple, pos('$1'), ['$2']}.
primary -> '(' expr ',' exprs ')' : {tuple, pos('$1'), ['$2' | '$4']}.
primary -> '[' ']' : {list, pos('$1'), []}.
primary -> '[' exprs ']' : {list, pos('$1'), '$2'}.
primary -> '{' '}' : {map, pos('$1'), []}.
primary -> '{' entries '}' : {map, pos('$1'), '$2'}.
primary -> 'fn' '(' params ')' block : {fn, pos('$1'), '$3', '$5'}.

cmp_op -> '==' : '$1'.
cmp_op -> '!=' : '$1'.
cmp_op -> '<' : '$1'.
cmp_op -> '<=' : '$1'.
cmp_op -> '>' : '$1'.
cmp_op -> '>=' : '$1'.
cmp_op -> 'is' : '$1'.
add_op -> '+' : '$1'.
add_op -> '-' : '$1'.
mul_op -> '*' : '$1'.
mul_op -> '/' : '$1'.
mul_op -> '%' : '$1'.
assign_op -> '=' : '$1'.
assign_op -> '+=' : '$1'.
assign_op -> '-=' : '$1'.
assign_op -> '*=' : '$1'.
assign_op -> '/=' : '$1'.

Erlang code.

%% Returns a token's position, {Line, Column}.
pos(Token) -> element(2, Token).

value({_, _, Value}) -> Value.

binop({Op, Pos}, Left, Right) -> {binop, Pos, Op, Left, Right}.

assign({Op, Pos}, Target, Expr) ->
    case Target of
        {var, _, _} -> {assign, Pos, Op, Target, Expr};
        {field, _, _} -> {assign, Pos, Op, Target, Expr};
        {index, _, _, _} -> {assign, Pos, Op, Target, Expr};
        _ -> return_error(Pos, "only a variable, a field or an element can be assigned to")
    end.

try_stmt(Pos, _Body, nil, nil, nil) ->
    return_error(Pos, "try needs a catch or a finally");
try_stmt(Pos, Body, Var, Handler, Finally) ->
    {'try', Pos, Body, Var, Handler, Finally}.

%% A dot follows only `this`, where it reads a field, or a module name,
%% where it names that module's function or definition. Module names are
%% capitalized, and nothing else may be.
dot({this, Pos}, Name, _) -> {field, Pos, Name};
dot({var, Pos, <<C, _/binary>> = Module}, Name, _) when C >= $A, C =< $Z ->
    {qualified, Pos, Module, Name};
dot(_, _, Pos) ->
    return_error(Pos, "a dot follows only `this` or a module name; read a map's key with m[\"key\"]").

%% Groups an actor's members by kind, keeping each kind in source order.
actor(Pos, Name, Members) ->
    Of = fun(Kind) -> [M || M <- Members, element(1, M) =:= Kind] end,
    {actor, Pos, Name, #{
        fields => Of(field),
        versions => Of(version),
        migrations => Of(migrate),
        functions => Of(fn_def),
        handlers => Of(on)
    }}.

version({ident, Pos, <<"version">>}, {int, _, N}) -> {version, Pos, N};
version({ident, Pos, _}, _) ->
    return_error(Pos, "an actor's body holds only fields, `version`, `migrate`, `fn` and `on`").

migrate({ident, Pos, <<"migrate">>}, From, Old, Params, Body) ->
    {migrate, Pos, From, [Old, Params], Body};
migrate({ident, Pos, _}, _, _, _, _) ->
    return_error(Pos, "an actor's body holds only fields, `version`, `migrate`, `fn` and `on`").
