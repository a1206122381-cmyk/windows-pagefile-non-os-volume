# PSScriptAnalyzer settings for this repository.
#
# The default rule set is mostly aimed at modules that ship cmdlets to other
# people. This is a single-file console tool, so a handful of rules are
# deliberately turned off. Everything else stays on, and lint.yml fails the
# build on any Error or Warning that survives these exclusions.
@{
    ExcludeRules = @(
        # A console tool writes to the console on purpose.
        'PSAvoidUsingWriteHost'

        # Commands are explicit (-Apply); this script does not promise a
        # -WhatIf / -Confirm contract.
        'PSUseShouldProcessForStateChangingFunctions'

        # Internal helpers; "Entries" and "Pagefiles" read better than the
        # singular forms, and they are not exported as public cmdlets.
        'PSUseSingularNouns'

        # Script-scope parameters are consumed inside functions, which the
        # analyser does not follow; real dead parameters are removed by hand.
        'PSReviewUnusedParameter'
    )
}
