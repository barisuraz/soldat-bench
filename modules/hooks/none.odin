package main

// No debug hook: the bot's own lib.role / lib.plan / lib.say calls are its whole record.

import "sr:core/game"

import bot "botsrc:bot"

hook :: proc(b: ^bot.Bots, g: ^game.Game) {}
