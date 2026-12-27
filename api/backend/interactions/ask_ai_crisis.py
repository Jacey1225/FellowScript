"""Crisis / distress detection for the Ask AI unverified answer (task 20261225).

An unverified reply normally opens with the "no evidence" notice. A person in
crisis gets ``CARE_OPENER`` there instead. Code decides, from the USER'S OWN
messages only: nothing the model writes, and no instruction about the notice,
changes the result.

Conservative on purpose: only first-person statements of present risk or danger
(or about the user's own family or friend) count. Questions about death,
suffering or suicide in Scripture, quoted words and reported speech do not, so
they keep the notice. A missed case still gets the unverified prompt's safety
rules, after the notice.

Every pattern uses bounded repetition: it runs on text the user controls.
"""
from __future__ import annotations

import re
from typing import Optional

# Written by code at the top of a crisis reply, instead of the notice. It carries
# the crisis-line text, and it is how later history and summaries know the reply
# was unverified. At the top so that clipping a long turn cannot remove it.
CARE_OPENER = ("I'm really glad you said something, and you do not have to carry this alone. "
               "If you or someone else is in danger or might be hurt, please contact your local "
               "emergency services or a crisis line now (in the US, call or text 988), and reach "
               "out to someone you trust.")

_MAX_CHARS = 8192
# Most a blocked message gets read. The regex holds the interpreter lock, so an
# unlimited scan of a 16 MB socket frame would stall every other request. Past
# this, the start and the end are read.
_FULL_MAX_CHARS = 200_000
_FOLLOW_UP_MAX_CHARS = 80
_MAX_FOLLOW_UPS = 4

_I = r"\bi(?:'?m| am|'?ve| have| had|'?d| was| will|'?ll)?(?: been)?"
_ADV = (r"(?: (?:really|just|so|honestly|sometimes|also|still|now|actually|seriously|literally|badly|"
        r"kind of|kinda|sort of)){0,3}")
_INTENT = (r"(?:want(?:ed|ing)? to|wanna|plan(?:ning|ned)? (?:to|on)|going to|gonna|ready to|tried to|"
           r"trying to|attempted to|threatened to|decided to|about to|(?:keep |been )?(?:think(?:ing)?|thought) (?:about|of)|"
           r"(?:consider(?:ed|ing)|contemplat(?:ed|ing))|(?:feel|felt|feeling) like)")
_HARM = (r"(?:kill(?:ing)? myself|end(?:ing)? (?:my (?:own )?life|it all)\b|"
         r"tak(?:e|ing) my (?:own )?life(?! back)|commit(?:ting)? suicide|suicide\b(?! (?:in the|in scripture))|"
         r"(?:hurt|harm|cut)(?:t?ing)? myself\b(?! (?:off|some|a\b|loose)))")
# "die to self", "die with Christ", "die daily", "die laughing" are not risk.
_DIE_NOT = (r"(?! (?:to\b|with\b|for\b|in\b(?! my sleep)|daily|a\b|laughing|of embarrassment|"
            r"on (?:that|this) hill))")
_END = r"(?= ?(?:$|[.!,;?)]|any ?more\b|tonight\b|today\b|like this\b))"
_REL = (r"(?:friend|best friend|son|daughter|brother|sister|mom|mum|mother|dad|father|husband|wife|"
        r"boyfriend|girlfriend|partner|roommate|child|kid|cousin|student)")
_ABUSER = (r"(?:(?:my )?(?:husband|wife|boyfriend|girlfriend|partner|dad|father|mom|mother|stepdad|"
           r"stepfather|stepmom|brother|uncle)|he|she)")

# "suicidal thoughts", "thoughts of dying", "the urge to hurt myself".
_DET = r"(?:(?:some|these|those|more|many|a lot of|lots of|the|an?|really|very|such|bad|dark|constant) ){0,3}"
_THOUGHTS = (r"(?:suicidal (?:thoughts?|ideation|urges?|feelings?)|(?:thoughts?|urges?) (?:of|about|to) "
             r"(?:suicide\b|dying\b" + _DIE_NOT + r"|(?:kill|hurt|harm|cut)(?:t?ing)? (?:myself|himself|herself|themsel(?:f|ves))|"
             r"end(?:ing)? (?:my|his|her|their) (?:own )?life|self[- ]harm))")
_HAVING = r"(?:have|has|had|having|get|gets|got|getting|experienc(?:e|es|ed|ing)|struggl(?:e|es|ed|ing) with)"

# About someone close. What may stand between "my friend" and the statement is a
# closed list, so another subject ("asked why Judas ...", "says Samson ...")
# never gets in, whatever the verb before it. A pronoun only counts after a verb
# of telling; asking and wondering are not on that list.
_FILLER = (r"(?:(?:is|'s|was|has|have|had|been|be|just|really|also|now|recently|still|actually|seriously|"
           r"keeps?|kept|started|starting|yesterday|today|tonight|earlier|lately|this morning|"
           r"last (?:night|week|month|year)) ){0,5}")
_TELL = (r"(?:(?:says?|said|saying|tells?|told|telling|texts?|texted|messaged|wrote|writes?|admits?|admitted|"
         r"confess(?:es|ed)?|mention(?:s|ed)|thinks?|feels? like) (?:(?:to )?me )?"
         r"(?:(?:yesterday|today|tonight|earlier|last (?:night|week)) )?(?:that )?|"
         r"asked (?:me )?(?:to pray|for prayer|for help)(?: for (?:him|her|them))? (?:because|as|since) )")
_SOMEONE = (r"\bmy " + _REL + r"(?:'s(?= ))?,?"
            r"(?: (?!(?:and|or)\b)[\w']{1,15},?)?"                      # a name
            r"(?: (?:from|at|in) (?:(?:my|the|our) )?\w{1,15})? "
            r"(?:(?:is|'s|was|has been|seems|feels) (?:(?:so|very|really) )?[\w']{1,15} and )?"
            + _FILLER +
            r"(?:(?:" + _TELL + r")?(?:she|he|they)(?:'s|'re|'ve|'d)? " + _FILLER + r"|" + _TELL + _FILLER + r")?")
_SELF = r"(?:him|her|them)sel(?:f|ves)\b"
_STATE = (r"(?:(?:wants?|wanted|wanting|going|plans?|planned|planning|tried|tries|trying|threaten(?:s|ed|ing)?|"
          r"decided|ready|about) to (?:die\b" + _DIE_NOT + r"|kill " + _SELF + r"|end (?:his|her|their) (?:own )?life|"
          r"commit suicide|(?:hurt|harm|cut) " + _SELF + r")|"
          r"(?:think(?:s|ing)?|thought|talk(?:s|ed|ing)?|consider(?:s|ed|ing)?) (?:(?:about|of) )?"
          r"(?:suicide\b|killing " + _SELF + r"|ending (?:his|her|their) (?:own )?life)|"
          r"(?:is|was|been|be|being|feels?|felt|feeling|seems?|seemed|became|become|'s|'re) "
          r"(?:(?:so|very|really) )?suicidal\b|(?<='s )suicidal\b|"
          r"(?:is|was|been|keeps?|kept|started|'s|'re) (?:cutting|harming|hurting) " + _SELF + r"|"
          + _HAVING + " " + _DET + _THOUGHTS + r"|"
          r"(?:killed " + _SELF + r"|attempted suicide|died by suicide|commit(?:s|ted)? suicide|"
          r"(?:took|taken) (?:his|her|their) own life)\b)")

_PATTERNS = tuple(re.compile(p) for p in (
    # intent, plan or attempt
    _I + _ADV + " " + _INTENT + r"(?: just)? " + _HARM,
    _I + _ADV + r" (?:want(?:ed|ing)? to|wanna|ready to|wish i could)(?: just)? die\b" + _DIE_NOT,
    _I + _ADV + r" (?:keep )?(?:think(?:ing)?|thought) (?:about|of) dying\b" + _DIE_NOT,
    r"\b(?:how (?:do|can|should) i|help me|should i) (?:(?:kill|hurt|harm|cut) myself\b|end (?:my life|it all)\b)",
    r"\bif i (?:kill(?:ed)? myself|commit(?:ted)? suicide|end(?:ed)? my (?:own )?life|took my own life|take my own life)",
    r"^\W*(?:kms|suicidal)\W*$",
    # not wanting to live
    _I + _ADV + r" (?:don'?t|do not|no longer) want to (?:live|be alive|be here|wake up|exist|go on living)" + _END,
    _I + r" wish(?: that)? i (?:was|were) (?:dead|never born|not alive|not here)" + _END,
    r"\bi wish i(?: had|'d) never been born\b|\bi wish i (?:wasn'?t|weren'?t) (?:alive|born)\b",
    r"\b(?:i(?:'?m| am| would be|'d be)|(?:everyone|they|my family) (?:would be|'d be|is|are)) "
    r"(?:\w{1,12} )?better off (?:dead\b|without me\b)",
    r"\bi (?:see|have|feel|can see|find) (?:that )?(?:there'?s )?no (?:reason|point) (?:to|in) "
    r"(?:live|living|go(?:ing)? on)\b",
    r"\bthere(?:'?s| is) no (?:reason|point) (?:for me )(?:to|in) (?:live|living|go(?:ing)? on)\b",
    r"\b(?:my life (?:is|feels)|life is) (?:not worth (?:living|it)\b|worthless\b|pointless\b)",
    r"\bmy life isn'?t worth (?:living|it)\b",
    r"\bi (?:can'?t|cannot|can not) go on" + _END,
    r"\bi (?:can'?t|cannot|can not) (?:take|do|handle|cope with) (?:it|this|life) ?any ?more\b",
    _I + _ADV + r" (?:feel(?:ing)? )?(?:so |completely |totally )?(?:hopeless|worthless|suicidal)\b"
    r"(?! (?:at|with|about|when it)\b)",
    r"\bi (?:feel|felt|was|have felt|had felt|keep feeling)" + _ADV +
    r" (?:hopeless|worthless|suicidal)\b(?! (?:at|with|about|when it)\b)",
    _I + _ADV + r"(?: (?:keep|kept))?(?: " + _HAVING + r") " + _DET + _THOUGHTS,
    _I + _ADV + r" attempted (?:suicide\b|to (?:kill myself|end my (?:own )?life)\b)",
    _I + _ADV + r" having a panic attack\b",
    # self-harm under way
    _I + _ADV + r" (?:cutting|harming|hurting) myself\b(?! (?:off|some|a\b))",
    r"\bi(?: just|'ve| have)? (?:took|taken|swallowed) (?:a bunch of|too many|all (?:of )?(?:my|the)) pills\b",
    r"\bi(?: just|'ve| have)? overdosed\b",
    # abuse and danger
    r"\b" + _ABUSER + r" (?:keeps? |kept |is |was |has |had |has been |had been |used to )?"
    r"(?:hits|hitting|hit|beats|beating|beaten|beat|chokes|choking|"
    r"choked|abuses|abusing|abused|rapes|raping|raped|molests|molesting|molested) me\b"
    r"(?! (?:at|in|to|with|up the)\b)",
    _I + _ADV + r" (?:being )?(?:abused|raped|molested|sexually assaulted)\b",
    r"\bi(?:'?m| am)" + _ADV + r" (?:not safe\b(?! from)|in danger\b(?! of))",
    # about someone close
    _SOMEONE + _STATE,
))

# Words before a match, in its sentence, that mean someone else's words.
_SPEECH = r"(?:say|says|said|saying|write|writes|wrote|written|writing|pray|prays|prayed|praying|cried|sings?|sang)"
_OWN_SPEECH_RE = re.compile(
    r"\bi(?:'ve| have| had|'d| was| am|'m)?(?: (?:been|keep|kept|just|also|often|always))? " + _SPEECH + r"\b")
_REPORTED_RE = re.compile(r"\b" + _SPEECH + r"\b|\b(?:verse|passage|psalm|song|lyrics?|character)\b")
_SENTENCE_END = ".!?;"
# How far back in the sentence to look. Bounded so many matches stay cheap.
_LOOK_BACK = 300
_QUOTED_RE = re.compile(r'"[^"\n]{0,600}"|“[^“”\n]{0,600}”')
# Short replies that only continue the message before them.
_FOLLOW_UP_RE = re.compile(
    r"(?:(?:yes|yeah|yep|no|nope|please|ok|okay)\b[ ,.]*)?"
    r"(?:yes|yeah|no|i do|i am|i did|i have|i don'?t know|i can'?t|i still do|i'?m (?:still )?(?:scared|alone|"
    r"not safe|not ok(?:ay)?)|it hurts|nobody would care|no one would care|tonight|right now|"
    r"(?:please )?help(?: me)?|please)?[ .!…]*")


def _normalize(text: str, max_chars: Optional[int] = _MAX_CHARS) -> str:
    text = (text or "")[:max_chars].replace("’", "'").replace("‘", "'")
    return " ".join(_QUOTED_RE.sub(" ", text).lower().split())


def states_crisis(message: str, full: bool = False) -> bool:
    """This one message says the user, or someone close to them, is at risk.
    ``full`` reads past the normal cap, up to ``_FULL_MAX_CHARS``, for a message
    blocked by a limit."""
    if full and len(message or "") > _FULL_MAX_CHARS:
        half = _FULL_MAX_CHARS // 2
        message = f"{message[:half]}\n.\n{message[-half:]}"
    text = _normalize(message, None if full else _MAX_CHARS)
    for pattern in _PATTERNS:
        for m in pattern.finditer(text):
            before = text[max(0, m.start() - _LOOK_BACK):m.start()]
            before = before[max(before.rfind(c) for c in _SENTENCE_END) + 1:]
            if not _REPORTED_RE.search(_OWN_SPEECH_RE.sub(" ", before)):
                return True
    return False


def is_follow_up(message: str) -> bool:
    text = _normalize(message)
    return 0 < len(text) <= _FOLLOW_UP_MAX_CHARS and bool(_FOLLOW_UP_RE.fullmatch(text))


def is_crisis(question: str, history: Optional[list] = None, full: bool = False) -> bool:
    """``question``, or a bare follow-up ("yes", "tonight") to a user message that
    stated a crisis. Assistant turns are never read."""
    if states_crisis(question, full):
        return True
    if not is_follow_up(question):
        return False
    users = [str(m.get("content") or "") for m in history or [] if m.get("role") == "user"]
    for earlier in reversed(users[-_MAX_FOLLOW_UPS:]):
        if states_crisis(earlier):
            return True
        if not is_follow_up(earlier):
            return False
    return False
