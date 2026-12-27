module Translations.EnUs exposing (enUsTranslations)

import Translations.Ids exposing (TranslationId(..))


enUsTranslations : TranslationId -> String
enUsTranslations tid =
    case tid of
        TidApiErrorAdminAlreadyExists ->
            "An admin account already exists. Log in instead."

        TidApiErrorApiKeyLimitReached ->
            "You already have the most active API keys allowed. Revoke one first."

        TidApiErrorApiKeyNotFound ->
            "That API key no longer exists. Reload the page to see the current list."

        TidApiErrorBadBody ->
            "The server returned an unexpected response. Refresh the page and try again."

        TidApiErrorBadUrl ->
            "Could not connect to the server. Refresh the page and try again."

        TidApiErrorCannotDisableAdmin ->
            "An admin account can't be disabled."

        TidApiErrorIdentityDisabled ->
            "This account is disabled. Ask an admin to enable it."

        TidApiErrorInsufficientScope ->
            "You don't have permission to do that."

        TidApiErrorInvalidApiKeyExpiry ->
            "Choose a different expiry for this API key."

        TidApiErrorInvalidApiKeyName ->
            "That key name can't be used. Try a shorter one."

        TidApiErrorInvalidApiKeyScope ->
            "Choose what this API key can access."

        TidApiErrorInvalidCredentials ->
            "Wrong username or password."

        TidApiErrorInvalidPassword ->
            "Use a password of 8 to 256 characters."

        TidApiErrorNetwork ->
            "Could not reach the server. Check your connection and try again."

        TidApiErrorRateLimited ->
            "Too many requests. Please wait before trying again."

        TidApiErrorRateLimitedSeconds hole0 ->
            "Too many requests. Try again in " ++ hole0 ++ " seconds."

        TidApiErrorServer ->
            "The server could not complete the request. Try again."

        TidApiErrorTimeout ->
            "The server took too long to respond. Try again."

        TidApiErrorUsernameTaken ->
            "That username is already taken."

        TidApiKeysConfirmRevoke ->
            "Revoke key"

        TidApiKeysCopied ->
            "Copied"

        TidApiKeysCopy ->
            "Copy"

        TidApiKeysCopyAria ->
            "Copy API key to clipboard"

        TidApiKeysCopyFailed ->
            "Copy failed — select the key manually."

        TidApiKeysCopying ->
            "Copying…"

        TidApiKeysCreate ->
            "Create API key"

        TidApiKeysCreateDescription ->
            "Name the key so you can recognize it later."

        TidApiKeysCreateTitle ->
            "Create API key"

        TidApiKeysCreatedOn hole0 ->
            "Created " ++ hole0

        TidApiKeysCreatedTitle ->
            "API key created"

        TidApiKeysCreatedWarning ->
            "Copy this key now. It will not be shown again."

        TidApiKeysDescription ->
            "API keys let scripts and tools access your data. Treat them like passwords."

        TidApiKeysDetails ->
            "Key details"

        TidApiKeysDone ->
            "Done"

        TidApiKeysEmpty ->
            "You don't have any API keys yet."

        TidApiKeysExpires hole0 ->
            "Expires " ++ hole0

        TidApiKeysExpiry ->
            "Expiry"

        TidApiKeysExpiry30Days ->
            "30 days"

        TidApiKeysExpiry365Days ->
            "1 year"

        TidApiKeysExpiry90Days ->
            "90 days"

        TidApiKeysExpiryNever ->
            "Never"

        TidApiKeysHint hole0 ->
            "Key hint: " ++ hole0

        TidApiKeysLastUsed hole0 ->
            "Last used " ++ hole0

        TidApiKeysName ->
            "Name"

        TidApiKeysNameInvalid ->
            "Name contains unsupported characters."

        TidApiKeysNameRequired ->
            "Name is required."

        TidApiKeysNameTooLong ->
            "Name must be 64 characters or fewer."

        TidApiKeysNeverExpires ->
            "Never expires"

        TidApiKeysNeverUsed ->
            "Never used"

        TidApiKeysRevoke ->
            "Revoke"

        TidApiKeysRevokeDescription hole0 hole1 ->
            "Anything using " ++ hole0 ++ " (" ++ hole1 ++ ") will stop working immediately."

        TidApiKeysRevokeNamed hole0 ->
            "Revoke " ++ hole0

        TidApiKeysRevokeTitle ->
            "Revoke API key?"

        TidApiKeysRevoking ->
            "Revoking..."

        TidApiKeysScope ->
            "Scope"

        TidApiKeysScopeRead ->
            "Read only"

        TidApiKeysScopeReadDescription ->
            "Can read your diary, foods, meals, goals, and preferences."

        TidApiKeysScopeReadWrite ->
            "Read and write"

        TidApiKeysScopeReadWriteDescription ->
            "Can read and change your diary, foods, meals, goals, and preferences."

        TidApiKeysScopeUnknown ->
            "Unknown scope"

        TidApiKeysSecretLabel ->
            "API key secret"

        TidApiKeysUsage ->
            "Send it in the Authorization header:"

        TidApiKeysUsageExample ->
            "Authorization: Bearer <your API key>"

        TidAssistantApplyReplacesForm ->
            "Applying this draft will replace the values already in the form."

        TidAssistantApplyToForm ->
            "Apply to form"

        TidAssistantApplying ->
            "Applying…"

        TidAssistantAskForChanges ->
            "Ask for changes"

        TidAssistantBusy ->
            "The assistant is busy. Wait a moment, then retry."

        TidAssistantCancelChanges ->
            "Cancel changes"

        TidAssistantChangesLabel ->
            "What should change?"

        TidAssistantChangesPlaceholder ->
            "For example: use 250 g and reduce the oil"

        TidAssistantChooseMorePhotos ->
            "Choose more photos"

        TidAssistantChoosePhotos ->
            "Choose photos"

        TidAssistantConversation ->
            "Conversation"

        TidAssistantConversationEmpty ->
            "A conversation must contain a message."

        TidAssistantConversationFull ->
            "This conversation is full. Start a new assistant session."

        TidAssistantConversationMessageRequired ->
            "A conversation message is required."

        TidAssistantConversationMessageTooLong ->
            "Conversation messages must be 4,000 characters or fewer."

        TidAssistantDefaultQuantity ->
            "Default quantity"

        TidAssistantDescriptionLabel ->
            "Food description or answer"

        TidAssistantDescriptionPlaceholder ->
            "For example: one bowl of dal, about 300 g"

        TidAssistantDraftFailed ->
            "The assistant could not create a draft. Please retry."

        TidAssistantDraftPreview ->
            "Draft preview"

        TidAssistantEstimateFood ->
            "Estimate food"

        TidAssistantEstimateNotes ->
            "Estimate notes"

        TidAssistantEstimatePrefix hole0 ->
            "Estimate: " ++ hole0

        TidAssistantGeneratingDraft ->
            "Generating draft…"

        TidAssistantHideAdditionalNutrients ->
            "Hide additional nutrients"

        TidAssistantLoadingPreview ->
            "Loading preview…"

        TidAssistantNetworkError ->
            "The assistant could not be reached. Check your connection and retry."

        TidAssistantNewSession ->
            "New session"

        TidAssistantNoNutrientsSuggested ->
            "None suggested."

        TidAssistantNutritionPer100g ->
            "Nutrition per 100 g"

        TidAssistantPhotoLimit ->
            "Only four photos can be attached."

        TidAssistantPhotoTooLarge ->
            "Each photo must be 15 MiB or smaller."

        TidAssistantPhotoTypes ->
            "Photos must be JPEG, PNG, or WebP."

        TidAssistantPhotosMax ->
            "Four photos attached (maximum)."

        TidAssistantPhotosOptional ->
            "Photos (optional)"

        TidAssistantPhotosTotalTooLarge ->
            "Photos together must be 40 MiB or smaller."

        TidAssistantRateLimitedRetry hole0 ->
            "The assistant is busy. Try again in " ++ hole0 ++ " seconds."

        TidAssistantRemovePhoto ->
            "Remove photo"

        TidAssistantReplaceFormValues ->
            "Replace form values"

        TidAssistantRetryLastRequest ->
            "Retry last request"

        TidAssistantReviewEstimate ->
            "Review estimate"

        TidAssistantReviewEstimatePrefix hole0 ->
            "Review estimate: " ++ hole0

        TidAssistantReviewFoodEstimate ->
            "Review food estimate"

        TidAssistantReviewNutritionTotalsNote ->
            "Nutrition values are totals for the entire portion you are logging."

        TidAssistantRoleAssistant ->
            "CalCo assistant"

        TidAssistantRoleUser ->
            "You"

        TidAssistantSend ->
            "Send"

        TidAssistantServingConversion hole0 hole1 ->
            "1 " ++ hole0 ++ " = " ++ hole1 ++ " g"

        TidAssistantSessionExpired ->
            "Your session has expired."

        TidAssistantShowAdditionalNutrients ->
            "Show additional nutrients"

        TidAssistantStartNewSession ->
            "Start new session"

        TidAssistantStartNewSessionBody ->
            "The current conversation and draft will be discarded. Your food form will not be changed."

        TidAssistantStartNewSessionTitle ->
            "Start new session?"

        TidAssistantStatusCheckFailed ->
            "Food-assistant availability could not be checked."

        TidAssistantTakePhoto ->
            "Take photo"

        TidAssistantTakePhotoAria ->
            "Take a food photo"

        TidAssistantTimeout ->
            "The assistant took too long to respond. Please retry."

        TidAssistantUnavailable ->
            "Food assistance is unavailable on this deployment."

        TidCalendarMonthApril ->
            "April"

        TidCalendarMonthAugust ->
            "August"

        TidCalendarMonthDecember ->
            "December"

        TidCalendarMonthFebruary ->
            "February"

        TidCalendarMonthJanuary ->
            "January"

        TidCalendarMonthJuly ->
            "July"

        TidCalendarMonthJune ->
            "June"

        TidCalendarMonthMarch ->
            "March"

        TidCalendarMonthMay ->
            "May"

        TidCalendarMonthNovember ->
            "November"

        TidCalendarMonthOctober ->
            "October"

        TidCalendarMonthSeptember ->
            "September"

        TidCalendarMonthYear hole0 hole1 ->
            hole0 ++ " " ++ hole1

        TidChatDone ->
            "Done"

        TidChatEditEntry ->
            "Edit entry"

        TidChatEditFood ->
            "Edit food"

        TidChatEditHint ->
            "Tap a row to edit it"

        TidChatErrorInvalidAmount hole0 ->
            "Enter a valid amount for " ++ hole0 ++ "."

        TidChatErrorInvalidFood ->
            "Some of its numbers are not valid. Edit the food first."

        TidChatEstimate ->
            "Estimate"

        TidChatFoundOnline hole0 ->
            "Found online · " ++ hole0

        TidChatFromYourMessage ->
            "From your message"

        TidChatIncomplete ->
            "That was too much to do in one message. Ask for less at a time."

        TidChatIntroBody ->
            "For example: two rotis and dal for lunch. You check everything on a card before it is saved. Foods you don't have yet may be looked up on the web."

        TidChatIntroTitle ->
            "What did you eat?"

        TidChatMaybeSaved hole0 ->
            hole0 ++ " It may have been saved. Check before you retry."

        TidChatNew ->
            "New chat"

        TidChatNewConfirmBody ->
            "The card has changes you haven't saved. They will be discarded."

        TidChatNewConfirmTitle ->
            "Start a new chat?"

        TidChatNewFood ->
            "New food"

        TidChatNotSaved hole0 ->
            "Not saved. " ++ hole0

        TidChatOpenPage ->
            "Open the page"

        TidChatPer100g ->
            "per 100 g"

        TidChatPromptFirst ->
            "Describe a food or meal"

        TidChatPromptNext ->
            "Add or change something"

        TidChatRemoveFromCard ->
            "Remove from card"

        TidChatSaveAll ->
            "Save all"

        TidChatSaveFoodFirst ->
            "Save the new food first."

        TidChatSaveRest ->
            "Save the rest"

        TidChatSaved ->
            "Saved"

        TidChatSavedCount hole0 hole1 ->
            hole0 ++ " of " ++ hole1 ++ " saved"

        TidChatSavedNote hole0 ->
            "Saved: " ++ hole0

        TidChatSearchedWeb hole0 ->
            "Searched the web for “" ++ hole0 ++ "”"

        TidChatTotal ->
            "Total"

        TidChatUnavailableBody ->
            "This server has not turned on AI chat. You can still search and add foods yourself."

        TidChatUnavailableTitle ->
            "AI is unavailable"

        TidChatWarningAmbiguousColumn ->
            "The page may mix per 100 g and per serving values."

        TidChatWarningBasisAssumed ->
            "The page doesn't say what amount its values are for. Per 100 g is assumed."

        TidChatWarningConvertedFromServing ->
            "Worked out from a serving size."

        TidChatWarningEnergyMismatch ->
            "The calories don't match the protein, carbs and fat."

        TidChatWarningNameDiffers ->
            "The page's name differs from yours."

        TidChatWarningSourcesDisagree ->
            "Other pages give different values."

        TidChatWorking ->
            "Working on it…"

        TidCommonCancel ->
            "Cancel"

        TidCommonClose ->
            "Close"

        TidCommonCreated ->
            "Created"

        TidCommonCreating ->
            "Creating..."

        TidCommonDisplayName ->
            "Display name"

        TidCommonLoading ->
            "Loading..."

        TidCommonNewVersionAvailable ->
            "New version available"

        TidCommonNoneSuggested ->
            "None suggested"

        TidCommonNotSpecified ->
            "Not specified"

        TidCommonPassword ->
            "Password"

        TidCommonProfile ->
            "Profile"

        TidCommonRouteNotMigrated ->
            "This route is not migrated yet."

        TidCommonSave ->
            "Save"

        TidCommonSaving ->
            "Saving..."

        TidCommonSignedIn ->
            "Signed in"

        TidCommonSignedInAs hole0 ->
            "Signed in as " ++ hole0

        TidCommonStatus ->
            "Status"

        TidCommonTapToRefresh ->
            "Tap to refresh"

        TidCommonThemeDark ->
            "Dark"

        TidCommonThemeLight ->
            "Light"

        TidCommonThemeSystem ->
            "System"

        TidCommonUsername ->
            "Username"

        TidCommonUsernameRequired ->
            "Username is required"

        TidCustomFoodConfirmDelete ->
            "Confirm delete"

        TidCustomFoodDelete ->
            "Delete food"

        TidCustomFoodDeleteConfirmDescription ->
            "This will permanently remove the custom food."

        TidCustomFoodDeleteConfirmTitle ->
            "Delete food?"

        TidCustomFoodDeleting ->
            "Deleting..."

        TidCustomFoodDuplicateServingUnit hole0 ->
            "Each serving must use a unique unit (duplicate: " ++ hole0 ++ ")"

        TidCustomFoodEnterManually ->
            "Enter manually"

        TidCustomFoodInvalidDefaultPortion ->
            "Default portion must be grams or use a configured serving unit"

        TidCustomFoodInvalidNutrientAmount hole0 ->
            "Nutrient amount must be a non-negative number (got: " ++ hole0 ++ ")"

        TidCustomFoodInvalidServingGrams hole0 ->
            "Grams per serving unit must be a positive number (got: " ++ hole0 ++ ")"

        TidCustomFoodListEmpty ->
            "No items yet."

        TidCustomFoodNameRequired ->
            "Name is required"

        TidCustomFoodSave ->
            "Save food"

        TidDateMonthApr ->
            "Apr"

        TidDateMonthAug ->
            "Aug"

        TidDateMonthDec ->
            "Dec"

        TidDateMonthFeb ->
            "Feb"

        TidDateMonthJan ->
            "Jan"

        TidDateMonthJul ->
            "Jul"

        TidDateMonthJun ->
            "Jun"

        TidDateMonthMar ->
            "Mar"

        TidDateMonthMay ->
            "May"

        TidDateMonthNov ->
            "Nov"

        TidDateMonthOct ->
            "Oct"

        TidDateMonthSep ->
            "Sep"

        TidDateWeekdayFriday ->
            "Friday"

        TidDateWeekdayMonday ->
            "Monday"

        TidDateWeekdaySaturday ->
            "Saturday"

        TidDateWeekdaySunday ->
            "Sunday"

        TidDateWeekdayThursday ->
            "Thursday"

        TidDateWeekdayTuesday ->
            "Tuesday"

        TidDateWeekdayWednesday ->
            "Wednesday"

        TidDiaryAddFood ->
            "Add food"

        TidDiaryCalendarDayAriaLogged hole0 hole1 ->
            hole0 ++ ", " ++ hole1 ++ " kilocalories logged"

        TidDiaryCalendarDayAriaNoFood hole0 ->
            hole0 ++ ", no food logged"

        TidDiaryCalendarLoadEarlier ->
            "Load earlier"

        TidDiaryCalendarWeekdayFri ->
            "F"

        TidDiaryCalendarWeekdayMon ->
            "M"

        TidDiaryCalendarWeekdaySat ->
            "S"

        TidDiaryCalendarWeekdaySun ->
            "S"

        TidDiaryCalendarWeekdayThu ->
            "T"

        TidDiaryCalendarWeekdayTue ->
            "T"

        TidDiaryCalendarWeekdayWed ->
            "W"

        TidDiaryCalories ->
            "CALORIES"

        TidDiaryCarbs ->
            "Carbs"

        TidDiaryDetails ->
            "Details"

        TidDiaryEditGoals ->
            "Edit goals"

        TidDiaryGoalMet ->
            "Goal met"

        TidDiaryKcal hole0 ->
            hole0 ++ " kcal"

        TidDiaryKcalEaten ->
            "kcal eaten"

        TidDiaryKcalLeft hole0 ->
            hole0 ++ " kcal left"

        TidDiaryKcalLeftUnit ->
            "kcal left"

        TidDiaryKcalOver hole0 ->
            hole0 ++ " kcal over"

        TidDiaryKcalOverUnit ->
            "kcal over"

        TidDiaryLogLatestFrom hole0 ->
            "Log latest from " ++ hole0

        TidDiaryLogging ->
            "Logging..."

        TidDiaryMacroGrams hole0 ->
            hole0 ++ " g"

        TidDiaryMacroGramsWithTarget hole0 hole1 ->
            hole0 ++ " / " ++ hole1 ++ " g"

        TidDiaryMacroLineGrams hole0 hole1 hole2 ->
            "Protein " ++ hole0 ++ " g · Carbs " ++ hole1 ++ " g · Fat " ++ hole2 ++ " g"

        TidDiaryMacroLinePercent hole0 hole1 hole2 ->
            "Protein " ++ hole0 ++ "% · Carbs " ++ hole1 ++ "% · Fat " ++ hole2 ++ "%"

        TidDiaryMacroModeGrams ->
            "Grams"

        TidDiaryMacroModePercent ->
            "Percent"

        TidDiaryMacroSummaryGrams hole0 hole1 hole2 ->
            "carbs " ++ hole0 ++ "g ⋅ protein " ++ hole1 ++ "g ⋅ fat " ++ hole2 ++ "g"

        TidDiaryMacroSummaryPercent hole0 hole1 hole2 ->
            "carbs " ++ hole0 ++ "% ⋅ protein " ++ hole1 ++ "% ⋅ fat " ++ hole2 ++ "%"

        TidDiaryMacros ->
            "Macros"

        TidDiaryManageMealSlots ->
            "Manage meal slots"

        TidDiaryNextDay ->
            "Next day"

        TidDiaryNoItems ->
            "No items"

        TidDiaryOfKcal hole0 ->
            "of " ++ hole0 ++ " kcal"

        TidDiaryOnTarget ->
            "On target"

        TidDiaryOpenCalendar ->
            "Open calendar"

        TidDiaryOpenCalendarFor hole0 ->
            "Open calendar for " ++ hole0

        TidDiaryOther ->
            "Other"

        TidDiaryPreviousDay ->
            "Previous day"

        TidDiaryProteinGoalReached ->
            "Protein goal reached"

        TidDiarySettingsMealSlotsDescription ->
            "Choose the fixed meal slots shown in your diary."

        TidDiarySettingsMealSlotsTitle ->
            "Meal slots"

        TidDiarySettingsSave ->
            "Save meal slots"

        TidDiarySettingsSaved ->
            "Saved"

        TidDiarySettingsSelectAtLeastOne ->
            "Select at least one meal slot."

        TidDiaryToday ->
            "Today"

        TidFoodEditorAddCategory ->
            "Add category"

        TidFoodEditorAddNutrient ->
            "+ Add nutrient"

        TidFoodEditorAddRowHint ->
            "Enter calories and macros (per 100g) to save."

        TidFoodEditorAddServing ->
            "+ Add serving"

        TidFoodEditorAmountForPortion ->
            "Amount for this portion"

        TidFoodEditorAmountPer100g ->
            "Amount per 100 g"

        TidFoodEditorBasicInfo ->
            "Basic info"

        TidFoodEditorBrand ->
            "Brand"

        TidFoodEditorCategories ->
            "Categories"

        TidFoodEditorCategoriesHint ->
            "Enter (or click Add) to tag this food."

        TidFoodEditorDateLabel ->
            "Date (YYYY-MM-DD)"

        TidFoodEditorDefaultPortion ->
            "Default portion"

        TidFoodEditorDefaultPortionHint100g ->
            "Optional. Food logging will start at 100 g."

        TidFoodEditorDefaultPortionHintCount ->
            "Enter how many of the selected serving to prefill."

        TidFoodEditorDefaultPortionHintGrams ->
            "Enter the gram amount to prefill when logging this food."

        TidFoodEditorDefaultPortionHintServing ->
            "Optional. Food logging will start with the first serving."

        TidFoodEditorDefaultQuantity ->
            "Default quantity"

        TidFoodEditorDefaultUnit ->
            "Default unit"

        TidFoodEditorErrorDuplicateNutrient ->
            "Each nutrient can only be added once."

        TidFoodEditorErrorDuplicateServingUnit hole0 ->
            "Each serving must use a unique unit (duplicate: " ++ hole0 ++ ")"

        TidFoodEditorErrorFoodNameRequired ->
            "Food name is required."

        TidFoodEditorErrorGreaterThanZero hole0 ->
            hole0 ++ " must be greater than zero."

        TidFoodEditorErrorInvalidDate ->
            "Enter a valid date in YYYY-MM-DD format."

        TidFoodEditorErrorInvalidDefaultPortion ->
            "Default portion must be grams or use a configured serving unit"

        TidFoodEditorErrorMissingCoreMacros ->
            "The estimate is missing calories or a required macronutrient."

        TidFoodEditorErrorNameRequired ->
            "Name is required"

        TidFoodEditorErrorNotConfigured ->
            "This editor is not configured for food logging."

        TidFoodEditorErrorNumberGreaterThanZero hole0 ->
            hole0 ++ " must be a number greater than zero."

        TidFoodEditorErrorNutrientAmountNonNegative hole0 ->
            "Nutrient amount must be a non-negative number (got: " ++ hole0 ++ ")"

        TidFoodEditorErrorNutrientRequired hole0 ->
            hole0 ++ " is required."

        TidFoodEditorErrorPortionTooLarge ->
            "The portion values are too large to calculate safely."

        TidFoodEditorErrorPortionWeightRequired ->
            "Weight of this logged portion is required."

        TidFoodEditorErrorRequiredNumber hole0 ->
            hole0 ++ " is required and must be a number."

        TidFoodEditorErrorSelectNutrient ->
            "Select a nutrient for every entered amount."

        TidFoodEditorErrorServingGramsPositive hole0 ->
            "Grams per serving unit must be a positive number (got: " ++ hole0 ++ ")"

        TidFoodEditorErrorUnsupportedNutrient hole0 ->
            "The estimate contains an unsupported nutrient: " ++ hole0

        TidFoodEditorErrorZeroOrGreater hole0 ->
            hole0 ++ " must be zero or greater."

        TidFoodEditorGrams ->
            "Grams"

        TidFoodEditorGramsPerUnit ->
            "Grams per unit"

        TidFoodEditorLabelEstimatedNutrient ->
            "Estimated nutrient"

        TidFoodEditorLabelPortionWeight ->
            "Weight of this logged portion"

        TidFoodEditorLabelSuggestedPortionWeight ->
            "Suggested portion weight"

        TidFoodEditorLogDetails ->
            "Log details"

        TidFoodEditorLoggedPortion ->
            "Logged portion"

        TidFoodEditorLoggedPortionHint ->
            "Describe the entire amount you are logging."

        TidFoodEditorMealNone ->
            "None"

        TidFoodEditorName ->
            "Name"

        TidFoodEditorNoCategories ->
            "No categories yet"

        TidFoodEditorNoDefault ->
            "No default"

        TidFoodEditorNotes ->
            "Notes (optional)"

        TidFoodEditorNutrientsTitle ->
            "Nutrients"

        TidFoodEditorPortionHint ->
            "Enter totals for the entire logged portion. Calories, protein, carbohydrates, and fat are required."

        TidFoodEditorPortionNutrition ->
            "Portion nutrition"

        TidFoodEditorPortionUnit ->
            "Portion unit"

        TidFoodEditorPortionWeightLabel ->
            "Weight of this logged portion (g)"

        TidFoodEditorRemove ->
            "Remove"

        TidFoodEditorSaveToFoods ->
            "Save to My foods"

        TidFoodEditorSaveToFoodsDescription ->
            "Save this as a reusable custom food before logging it."

        TidFoodEditorSelectNutrient ->
            "Select nutrient..."

        TidFoodEditorServings ->
            "Servings"

        TidFoodEditorServingsEmpty ->
            "Add a serving to define portions in cups, pieces, or other units."

        TidFoodEditorUnitPlaceholder ->
            "unit"

        TidFoodEditorUses hole0 ->
            hole0 ++ " uses"

        TidFoodLogAmountRequired ->
            "Amount is required."

        TidFoodLogDelete ->
            "Delete log"

        TidFoodLogDeleteConfirmDescription ->
            "This will permanently remove the log entry."

        TidFoodLogDeleteConfirmTitle ->
            "Delete log?"

        TidFoodLogInvalidDeviceDate ->
            "Could not read device date."

        TidFoodLogLogged hole0 ->
            "Logged " ++ hole0

        TidFoodLogNotes ->
            "Notes"

        TidFoodLogRetryLogging ->
            "Retry logging"

        TidFoodLogSavedNotLogged ->
            "Food was saved to My foods, but it could not be logged."

        TidFoodSearchAdHocDescription ->
            "Log a one-off food without saving it to your foods."

        TidFoodSearchAdHocTitle ->
            "Create an ad-hoc food log"

        TidFoodSearchAdding ->
            "Adding..."

        TidFoodSearchBarcodeNotFound ->
            "No food found for that barcode."

        TidFoodSearchCenterBarcode ->
            "Center the barcode on the guide."

        TidFoodSearchEmptyPrompt ->
            "Search for a food to get started."

        TidFoodSearchEnterBarcode ->
            "Enter barcode"

        TidFoodSearchEnterBarcodePrompt ->
            "Enter a barcode to look up a food."

        TidFoodSearchEnterManually ->
            "Enter manually"

        TidFoodSearchErrorCouldNotReadDate ->
            "Could not read selected date."

        TidFoodSearchErrorScannerStart ->
            "Could not start barcode scanner."

        TidFoodSearchNoCustomFoods ->
            "No custom foods found. Try a different search."

        TidFoodSearchNoFoods ->
            "No foods found. Try a different search."

        TidFoodSearchNoLoggedFoods ->
            "No logged foods found. Try a different search."

        TidFoodSearchNoRecents ->
            "No recent foods yet. Search for a food to get started."

        TidFoodSearchOpeningFood ->
            "Opening food."

        TidFoodSearchPromptAll ->
            "Search for a food"

        TidFoodSearchPromptCustom ->
            "Search your custom foods"

        TidFoodSearchPromptHistory ->
            "Search your logged foods"

        TidFoodSearchRecent ->
            "Recent"

        TidFoodSearchResults ->
            "Results"

        TidFoodSearchScan ->
            "Scan"

        TidFoodSearchScopeAll ->
            "All"

        TidFoodSearchScopeBarcode ->
            "Barcode"

        TidFoodSearchScopeCustom ->
            "Custom"

        TidFoodSearchScopeHistory ->
            "History"

        TidFoodSearchSearching ->
            "Searching"

        TidFoodSearchStarting ->
            "Starting"

        TidFoodSearchStartingCamera ->
            "Starting camera..."

        TidFoodShowLogging ->
            "Logging..."

        TidFoodShowPortion ->
            "Portion"

        TidGoalSettingsCalories ->
            "Calories"

        TidGoalSettingsCaloriesHint ->
            "kcal, in steps of 50 or type it"

        TidGoalSettingsCaloriesPerDay ->
            "Calories per day"

        TidGoalSettingsChangesFromToday ->
            "Goal changes apply from today; earlier diary days keep the goal that was effective for them."

        TidGoalSettingsDecrease hole0 ->
            "Decrease " ++ hole0

        TidGoalSettingsErrorCaloriesMacros ->
            "Calories must equal protein*4 + carbs*4 + fat*9."

        TidGoalSettingsErrorCaloriesPositive ->
            "Calories must be greater than 0."

        TidGoalSettingsErrorInvalidNumbers ->
            "Enter valid numbers for all goal fields."

        TidGoalSettingsErrorMacrosExceedCalories hole0 ->
            "Protein and fat already use " ++ hole0 ++ " kcal. Lower one of them or raise calories."

        TidGoalSettingsErrorMacrosNonNegative ->
            "Protein, carbs, and fat must be 0 or greater."

        TidGoalSettingsFat ->
            "Fat (g)"

        TidGoalSettingsIncrease hole0 ->
            "Increase " ++ hole0

        TidGoalSettingsProtein ->
            "Protein (g)"

        TidGoalSettingsSave ->
            "Save goals"

        TidGoalSettingsShare hole0 ->
            hole0 ++ "% of calories"

        TidGoalSettingsShareFillsRest hole0 ->
            hole0 ++ "%, fills the rest"

        TidGoalSettingsStatusDefaultAfter hole0 ->
            "Using backend defaults after " ++ hole0 ++ "."

        TidGoalSettingsStatusDefaultForDate ->
            "Using backend defaults for this date."

        TidGoalSettingsStatusSavedActive ->
            "Saved goals are active."

        TidGoalSettingsStatusSavedFrom hole0 ->
            "Saved goals effective from " ++ hole0 ++ "."

        TidLibraryBrowseTitle ->
            "Browse"

        TidLibraryFoodsDescription ->
            "Custom foods you've saved."

        TidLibraryMealsDescription ->
            "Meals you've built from your foods."

        TidLoginPasswordRequired ->
            "Password is required"

        TidLoginSessionExpired ->
            "Your session expired. Sign in to continue."

        TidLoginSubmit ->
            "Log in"

        TidLoginSubmitting ->
            "Logging in..."

        TidLoginTitle ->
            "Log in"

        TidMealAddComponent ->
            "+ Add component"

        TidMealComponentRequired ->
            "At least one component with a selected product is required"

        TidMealComponents ->
            "Components"

        TidMealComponentsCount hole0 ->
            hole0 ++ " components"

        TidMealDelete ->
            "Delete meal"

        TidMealDeleteConfirmDescription ->
            "This will permanently remove the meal."

        TidMealDeleteConfirmTitle ->
            "Delete meal?"

        TidMealListCreate ->
            "+ Create meal"

        TidMealNotes ->
            "Notes"

        TidMealQty ->
            "Qty"

        TidMealSearchProduct ->
            "Search product"

        TidMealSearchingFoods ->
            "Searching foods..."

        TidMealSlotBreakfast ->
            "Breakfast"

        TidMealSlotDinner ->
            "Dinner"

        TidMealSlotLateNightSnack ->
            "Late-night snack"

        TidMealSlotLunch ->
            "Lunch"

        TidMealSlotSnack ->
            "Snack"

        TidMealTotal ->
            "Total"

        TidMealTotalQuantity ->
            "Total quantity"

        TidMealTotalUnit ->
            "Total unit"

        TidMealUnknownFood ->
            "Unknown food"

        TidMealUpdate ->
            "Update meal"

        TidNavAdmin ->
            "Admin"

        TidNavAi ->
            "AI"

        TidNavApiKeys ->
            "API keys"

        TidNavBack ->
            "Back"

        TidNavDiary ->
            "Diary"

        TidNavFoods ->
            "Foods"

        TidNavLibrary ->
            "Library"

        TidNavLogout ->
            "Logout"

        TidNavMeals ->
            "Meals"

        TidNavMenu ->
            "Menu"

        TidNavMyFoods ->
            "My foods"

        TidNavMyMeals ->
            "My meals"

        TidNavSearch ->
            "Search"

        TidNavSearchFoods ->
            "Search foods"

        TidNavSettings ->
            "Settings"

        TidNotFoundBackToDiary ->
            "Back to diary"

        TidNutrientAddedSugars ->
            "Added sugars"

        TidNutrientCalcium ->
            "Calcium"

        TidNutrientCarbRich ->
            "Carb-rich"

        TidNutrientCarbohydrates ->
            "Carbohydrates"

        TidNutrientCarbs ->
            "Carbs"

        TidNutrientCholesterol ->
            "Cholesterol"

        TidNutrientEnergy ->
            "Energy"

        TidNutrientFat ->
            "Fat"

        TidNutrientFatRich ->
            "Fat-rich"

        TidNutrientFiber ->
            "Fiber"

        TidNutrientFolate ->
            "Folate"

        TidNutrientIron ->
            "Iron"

        TidNutrientMagnesium ->
            "Magnesium"

        TidNutrientMonounsaturatedFat ->
            "Monounsaturated fat"

        TidNutrientNutrition ->
            "Nutrition"

        TidNutrientOther ->
            "Other nutrients"

        TidNutrientPhosphorus ->
            "Phosphorus"

        TidNutrientPolyunsaturatedFat ->
            "Polyunsaturated fat"

        TidNutrientPotassium ->
            "Potassium"

        TidNutrientProtein ->
            "Protein"

        TidNutrientProteinRich ->
            "Protein-rich"

        TidNutrientSaturatedFat ->
            "Saturated fat"

        TidNutrientSodium ->
            "Sodium"

        TidNutrientStarch ->
            "Starch"

        TidNutrientSugar ->
            "Sugar"

        TidNutrientTableAmount ->
            "Amount"

        TidNutrientTableNutrient ->
            "Nutrient"

        TidNutrientTableUnit ->
            "Unit"

        TidNutrientTransFat ->
            "Trans fat"

        TidNutrientUnavailable ->
            "Unavailable"

        TidNutrientVitaminA ->
            "Vitamin A"

        TidNutrientVitaminB12 ->
            "Vitamin B12"

        TidNutrientVitaminB6 ->
            "Vitamin B6"

        TidNutrientVitaminC ->
            "Vitamin C"

        TidNutrientVitaminD ->
            "Vitamin D"

        TidNutrientVitaminE ->
            "Vitamin E"

        TidNutrientZinc ->
            "Zinc"

        TidNutritionDetailsAboutReferences ->
            "About these references"

        TidNutritionDetailsAdviceAddedSugar ->
            "Added sugars have a daily limit, not a target."

        TidNutritionDetailsAdviceCalcium ->
            "Calcium totals reflect your logged items."

        TidNutritionDetailsAdviceCholesterol ->
            "Dietary cholesterol is only one influence on blood cholesterol; saturated and trans fats are often more actionable."

        TidNutritionDetailsAdviceDefault ->
            "This reflects the items logged for this day."

        TidNutritionDetailsAdviceFiber ->
            "Fiber supports digestive health. One day below the reference does not indicate a deficiency."

        TidNutritionDetailsAdviceIron ->
            "Iron needs vary by life stage; this is a general reference."

        TidNutritionDetailsAdviceMagnesium ->
            "The FDA Daily Value is 420 mg. For adults, the National Academies’ 350 mg upper limit applies only to magnesium from supplements and medications, not food."

        TidNutritionDetailsAdvicePotassium ->
            "Potassium is shown against the FDA daily reference."

        TidNutritionDetailsAdviceSaturatedFat ->
            "This is a daily limit. Replacing some saturated fat with unsaturated fat is generally more useful than simply removing fat."

        TidNutritionDetailsAdviceSodium ->
            "Sodium is a daily limit, not a target to chase."

        TidNutritionDetailsAdviceSugar ->
            "Includes naturally occurring and added sugars; FDA sets no Daily Value for total sugars."

        TidNutritionDetailsAdviceTransFat ->
            "No FDA Daily Value; keep intake as low as practical."

        TidNutritionDetailsAdviceUnsaturatedFats ->
            "Unsaturated fats provide context for fat quality; there is no single FDA daily target."

        TidNutritionDetailsAdviceVitaminB12 ->
            "More than the daily reference is not shown as a warning."

        TidNutritionDetailsAdviceVitaminD ->
            "Vitamin D in logged items is only one part of your overall intake."

        TidNutritionDetailsDailyReferenceReached ->
            "Daily reference reached"

        TidNutritionDetailsFats ->
            "Fats"

        TidNutritionDetailsKnownMinimum ->
            "Known minimum"

        TidNutritionDetailsKnownMinimumAmount hole0 ->
            hole0 ++ " is a known minimum"

        TidNutritionDetailsLoggedItemsIncludedOne hole0 ->
            hole0 ++ " logged item is included in these daily totals."

        TidNutritionDetailsLoggedItemsIncludedOther hole0 ->
            hole0 ++ " logged items are included in these daily totals."

        TidNutritionDetailsMissingNutrientNotice ->
            "Some logged items do not report every nutrient, so those totals are unavailable."

        TidNutritionDetailsNextDay ->
            "Next day"

        TidNutritionDetailsNoDailyReference ->
            "No daily reference"

        TidNutritionDetailsNoData ->
            "No data"

        TidNutritionDetailsNoItemsLogged ->
            "No items were logged for this day, so nutrition details are unavailable."

        TidNutritionDetailsNoKnownAmount ->
            "No known amount"

        TidNutritionDetailsNoNutrientData ->
            "No nutrient data is available for this group."

        TidNutritionDetailsNutrientsToLimit ->
            "Nutrients to limit"

        TidNutritionDetailsOverDailyLimit hole0 ->
            hole0 ++ " over daily limit"

        TidNutritionDetailsOverview ->
            "Overview"

        TidNutritionDetailsOverviewEmpty ->
            "No overview data is available."

        TidNutritionDetailsPartialCoverageNotice ->
            "Some logged items have incomplete nutrition data. Partial amounts are known minimums."

        TidNutritionDetailsPartialData ->
            "Partial data"

        TidNutritionDetailsPreviousDay ->
            "Previous day"

        TidNutritionDetailsReferencesDescription hole0 hole1 hole2 hole3 ->
            "These comparisons use " ++ hole0 ++ " from " ++ hole1 ++ " (" ++ hole2 ++ ") for " ++ hole3 ++ ". They are informational daily comparisons, not medical diagnoses."

        TidNutritionDetailsRemaining hole0 ->
            hole0 ++ " remaining"

        TidNutritionDetailsToDailyReference hole0 ->
            hole0 ++ " to daily reference"

        TidNutritionDetailsUnknownOfAmount hole0 ->
            "— of " ++ hole0

        TidNutritionDetailsViewReferenceSource ->
            "View reference source"

        TidNutritionDetailsVitaminsMinerals ->
            "Vitamins & minerals"

        TidRingoBodyNotFound ->
            "This page doesn't exist."

        TidRingoBodyUnreachable ->
            "Check that the server is running and the server URL in Settings is right."

        TidRingoTitleForbidden ->
            "Admins only"

        TidRingoTitleMaintenance ->
            "Upgrading"

        TidRingoTitleNotFound ->
            "Page not found"

        TidRingoTitleRateLimited ->
            "Too many requests"

        TidRingoTitleServerError ->
            "Something went wrong"

        TidRingoTitleSignedOut ->
            "Signed out"

        TidRingoTitleUnreachable ->
            "Can't reach your server"

        TidSearchKcalPer100g hole0 ->
            hole0 ++ " kcal per 100 g"

        TidSettingsAccessTitle ->
            "Access"

        TidSettingsAccountTitle ->
            "Account"

        TidSettingsApiKeysSummary ->
            "Create and revoke keys for scripts and tools."

        TidSettingsLanguageTitle ->
            "Language"

        TidSettingsPreferencesTitle ->
            "Preferences"

        TidSettingsThemeTitle ->
            "Theme"

        TidSetupDescription ->
            "Create the admin account to get started."

        TidSetupPasswordMinLength ->
            "Password must be at least 8 characters"

        TidSetupSubmit ->
            "Create admin"

        TidSetupSubmitting ->
            "Creating..."

        TidSetupTitle ->
            "First-time setup"

        TidTitleAddToMealSlot hole0 ->
            "Add to " ++ hole0

        TidTitleAdmin ->
            "Admin"

        TidTitleAi ->
            "AI"

        TidTitleApiKeys ->
            "API keys"

        TidTitleCalendar ->
            "Calendar"

        TidTitleCreateFood ->
            "Create food"

        TidTitleCreateMeal ->
            "Create meal"

        TidTitleCreateUser ->
            "Create user"

        TidTitleCreateWithAi ->
            "Create with AI"

        TidTitleDiary ->
            "Diary"

        TidTitleDiarySettings ->
            "Diary settings"

        TidTitleEditFood ->
            "Edit food"

        TidTitleEditLog ->
            "Edit log"

        TidTitleEditMeal ->
            "Edit meal"

        TidTitleEditUser ->
            "Edit user"

        TidTitleFood ->
            "Food"

        TidTitleGoals ->
            "Goals"

        TidTitleLibrary ->
            "Library"

        TidTitleLogFood ->
            "Log food"

        TidTitleLogWithAi ->
            "Log with AI"

        TidTitleLogin ->
            "Login"

        TidTitleManualFoodLog ->
            "Manual food log"

        TidTitleMeal ->
            "Meal"

        TidTitleMyFoods ->
            "My foods"

        TidTitleMyMeals ->
            "My meals"

        TidTitleNutritionDetails ->
            "Nutrition details"

        TidTitleSearchFoods ->
            "Search foods"

        TidTitleSettings ->
            "Settings"

        TidTitleSetup ->
            "Setup"

        TidUiCategoryOverflowMore hole0 ->
            "+" ++ hole0 ++ " more"

        TidUiDetailRowLabelSuffix hole0 ->
            hole0 ++ ":"

        TidUiRemoveNamed hole0 ->
            "Remove " ++ hole0

        TidUiRetry ->
            "Retry"

        TidUiSelectPlaceholder ->
            "Select…"

        TidUiUnitWithCode hole0 hole1 ->
            hole0 ++ " (" ++ hole1 ++ ")"

        TidUsersCreateUser ->
            "+ Create user"

        TidUsersCredentials ->
            "Credentials"

        TidUsersDisableConfirmDescription ->
            "This user will no longer be able to sign in."

        TidUsersDisableConfirmTitle ->
            "Disable user?"

        TidUsersDisableUser ->
            "Disable user"

        TidUsersDisabling ->
            "Disabling..."

        TidUsersDisplayNameRequired ->
            "Display name is required"

        TidUsersEnableUser ->
            "Enable user"

        TidUsersEnabling ->
            "Enabling..."

        TidUsersInitialPassword ->
            "Initial password"

        TidUsersInitialPasswordRequired ->
            "Initial password is required"

        TidUsersLoadFailed hole0 ->
            "Unable to load user: " ++ hole0

        TidUsersNewPassword ->
            "New password"

        TidUsersNewPasswordRequired ->
            "New password is required"

        TidUsersResetPassword ->
            "Reset password"

        TidUsersResetting ->
            "Resetting..."

        TidUsersSectionTitle ->
            "Users"
