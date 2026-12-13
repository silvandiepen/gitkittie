def literal(value: str) -> str:
    """Keep a trailing semicolon from becoming a tmux command separator."""
    return value[:-1] + "\\;" if value.endswith(";") else value


def directory(value: str) -> str:
    """Protect a directory passed to tmux's format-expanding -c option."""
    return literal(value.replace("#", "##"))
