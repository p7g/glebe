# How to lay out a program

**A kind of record gets a module of its own, with no actor in it.** One function there makes the record with every key it will ever have, nil for those that are filled in later, so all other code reads its keys directly and never needs `Map.get`. The functions that read or change the record stand next to it. An actor that keeps records calls them.

**An actor's messages stay inside its module.** Next to the actor stand a function that starts it and one function for each message. Other modules call those functions and never write a `call` or `send` to that actor themselves, so a misspelled name or a missing argument fails when the code loads, not when it runs.

**A thing with a life of its own gets an actor of its own.** Give each one an actor when it has a name or an owner, keeps its own state between messages, and goes on independently of the others, so that one that is slow or fails holds up none of the rest. An actor that starts them holds only references to them, and what belongs to one is in the fields of its own actor. Keep things as records in one actor when that actor works through them together, or when they only change as a step of its own work.
