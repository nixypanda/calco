module Component.ChatRowEditor exposing
    ( Model
    , Msg(..)
    , NutrientField
    , OutMsg(..)
    , Problem
    , ServingField
    , Subject
    , initFood
    , initLog
    , update
    , view
    )

{-| Edits one row of the AI chat's card in place. Nothing is sent to the server
here.
-}

import Data.AssistantChat as AssistantChat exposing (CardFood, CardItem(..), CardLog)
import Data.FoodAssistant exposing (FoodDraft)
import Data.MealSlot as MealSlot exposing (MealSlot)
import Data.Nutrition exposing (NutrientAmount)
import Element exposing (Element)
import I18n
import Lib.Date as LocalDate
import Lib.Number as Number
import Lib.Text as Text
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language)
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Input as UiInput
import Ui.Surface as Surface
import Ui.Typography as Typography
import View.Nutrients



-- MODEL


type alias Model =
    { subject : Subject
    , name : String
    , brand : String
    , nutrients : List NutrientField
    , servings : List ServingField
    , amount : String
    , scaledAmount : Maybe Float
    , date : String
    , mealSlot : Maybe MealSlot
    , mealSlotOpen : Bool
    , error : Maybe Problem
    }


type Subject
    = FoodSubject CardFood
    | LogSubject CardLog


{-| `value` is the exact number behind the rounded `text`, so repeated changes of
the amount don't drift.
-}
type alias NutrientField =
    { code : String, unit : String, value : Maybe Float, text : String }


type alias ServingField =
    { unit : String, grams : String }


type Problem
    = NameMissing
    | AmountInvalid
    | DateInvalid
    | NutrientInvalid String
    | ServingInvalid String


initFood : CardFood -> Model
initFood food =
    let
        known : List String
        known =
            List.map .code food.draft.nutrients

        missing : List NutrientField
        missing =
            requiredCodes
                |> List.filter (\code -> not (List.member code known))
                |> List.map (\code -> nutrientField code (AssistantChat.nutrientUnit code) Nothing)
    in
    { subject = FoodSubject food
    , name = food.draft.name
    , brand = Maybe.withDefault "" food.draft.brand
    , nutrients =
        List.map
            (\nutrient ->
                nutrientField nutrient.code
                    (AssistantChat.nutrientUnit nutrient.code)
                    (AssistantChat.parseAmount nutrient.amountPer100g)
            )
            food.draft.nutrients
            ++ missing
    , servings =
        List.map (\serving -> { unit = serving.unit, grams = serving.gramsPerUnit })
            food.draft.servings
    , amount = ""
    , scaledAmount = Nothing
    , date = ""
    , mealSlot = Nothing
    , mealSlotOpen = False
    , error = Nothing
    }


initLog : CardLog -> Model
initLog log =
    { subject = LogSubject log
    , name = log.name
    , brand = Maybe.withDefault "" log.brand
    , nutrients =
        List.map
            (\nutrient ->
                nutrientField nutrient.code
                    nutrient.unit
                    (AssistantChat.parseAmount nutrient.amount)
            )
            log.nutrients
    , servings = []
    , amount = log.quantity.amount
    , scaledAmount = positiveAmount log.quantity.amount
    , date = LocalDate.format log.logDate
    , mealSlot = log.mealSlot
    , mealSlotOpen = False
    , error = Nothing
    }


nutrientField : String -> String -> Maybe Float -> NutrientField
nutrientField code unit value =
    { code = code
    , unit = unit
    , value = value
    , text = Maybe.map (Number.toFixedTrimmed 2) value |> Maybe.withDefault ""
    }


requiredCodes : List String
requiredCodes =
    [ "ENERGY_KCAL", "PROTEIN_G", "CARBS_G", "FAT_G" ]


positiveAmount : String -> Maybe Float
positiveAmount raw =
    AssistantChat.parseAmount raw
        |> Maybe.andThen
            (\value ->
                if value > 0 then
                    Just value

                else
                    Nothing
            )


{-| Only a one-off log stores its own name and nutrients; the others take them
from the food.
-}
canEditValues : Model -> Bool
canEditValues model =
    case model.subject of
        FoodSubject _ ->
            True

        LogSubject log ->
            log.item == OneOffItem



-- UPDATE


type Msg
    = NameChanged String
    | BrandChanged String
    | AmountChanged String
    | NutrientChanged String String
    | ServingChanged String String
    | DateChanged String
    | MealSlotToggled
    | MealSlotChanged (Maybe MealSlot)
    | DoneClicked
    | CancelClicked
    | RemoveClicked


type OutMsg
    = NoOutMsg
    | FoodEdited CardFood
    | LogEdited CardLog
    | RemoveRequested
    | Cancelled


update : Msg -> Model -> ( Model, OutMsg )
update msg shown =
    let
        model : Model
        model =
            { shown | error = Nothing }
    in
    case msg of
        NameChanged name ->
            ( { model | name = name }, NoOutMsg )

        BrandChanged brand ->
            ( { model | brand = brand }, NoOutMsg )

        AmountChanged amount ->
            ( scaleNutrients { model | amount = amount }, NoOutMsg )

        NutrientChanged code text ->
            ( { model
                | nutrients =
                    updateWhen (\field -> field.code == code)
                        (\field ->
                            { field | text = text, value = AssistantChat.parseAmount text }
                        )
                        model.nutrients
              }
            , NoOutMsg
            )

        ServingChanged unit grams ->
            ( { model
                | servings =
                    updateWhen (\field -> field.unit == unit)
                        (\field -> { field | grams = grams })
                        model.servings
              }
            , NoOutMsg
            )

        DateChanged date ->
            ( { model | date = date }, NoOutMsg )

        MealSlotToggled ->
            ( { model | mealSlotOpen = not model.mealSlotOpen }, NoOutMsg )

        MealSlotChanged slot ->
            ( { model | mealSlot = slot, mealSlotOpen = False }, NoOutMsg )

        DoneClicked ->
            case edited model of
                Ok outMsg ->
                    ( model, outMsg )

                Err problem ->
                    ( { model | error = Just problem }, NoOutMsg )

        CancelClicked ->
            ( model, Cancelled )

        RemoveClicked ->
            ( model, RemoveRequested )


updateWhen : (a -> Bool) -> (a -> a) -> List a -> List a
updateWhen matches change =
    List.map
        (\item ->
            if matches item then
                change item

            else
                item
        )


scaleNutrients : Model -> Model
scaleNutrients model =
    case ( positiveAmount model.amount, model.scaledAmount ) of
        ( Just amount, Just previous ) ->
            { model
                | scaledAmount = Just amount
                , nutrients =
                    List.map
                        (\field ->
                            nutrientField field.code
                                field.unit
                                (Maybe.map (\value -> value * amount / previous) field.value)
                        )
                        model.nutrients
            }

        _ ->
            model


edited : Model -> Result Problem OutMsg
edited model =
    case ( Text.blankToMaybe model.name, firstNutrientProblem model ) of
        ( Nothing, _ ) ->
            Err NameMissing

        ( _, Just problem ) ->
            Err problem

        ( Just name, Nothing ) ->
            case model.subject of
                FoodSubject food ->
                    editedFood name food model

                LogSubject log ->
                    editedLog name log model


firstNutrientProblem : Model -> Maybe Problem
firstNutrientProblem model =
    let
        required : String -> Bool
        required code =
            case model.subject of
                FoodSubject _ ->
                    List.member code requiredCodes

                LogSubject _ ->
                    False
    in
    model.nutrients
        |> List.filter
            (\field ->
                field.value == Nothing && (required field.code || not (Text.isBlank field.text))
            )
        |> List.head
        |> Maybe.map (NutrientInvalid << .code)


editedFood : String -> CardFood -> Model -> Result Problem OutMsg
editedFood name food model =
    let
        draft : FoodDraft
        draft =
            food.draft
    in
    case List.filter (\field -> positiveAmount field.grams == Nothing) model.servings of
        field :: _ ->
            Err (ServingInvalid field.unit)

        [] ->
            Ok
                (FoodEdited
                    { food
                        | draft =
                            { draft
                                | name = name
                                , brand = Text.blankToMaybe model.brand
                                , nutrients =
                                    amounts model.nutrients
                                        |> List.map
                                            (\nutrient ->
                                                { code = nutrient.code
                                                , amountPer100g = nutrient.amount
                                                }
                                            )
                                , servings =
                                    List.map
                                        (\field ->
                                            { unit = field.unit
                                            , gramsPerUnit = canonicalAmount field.grams
                                            }
                                        )
                                        model.servings
                            }
                    }
                )


editedLog : String -> CardLog -> Model -> Result Problem OutMsg
editedLog name log model =
    case ( positiveAmount model.amount, LocalDate.fromString (String.trim model.date) ) of
        ( Nothing, _ ) ->
            Err AmountInvalid

        ( _, Nothing ) ->
            Err DateInvalid

        ( Just _, Just date ) ->
            let
                moved : CardLog
                moved =
                    { log
                        | logDate = date
                        , mealSlot = model.mealSlot
                        , quantity =
                            { amount = canonicalAmount model.amount, unit = log.quantity.unit }
                        , nutrients = amounts model.nutrients
                    }
            in
            Ok
                (LogEdited
                    (if canEditValues model then
                        { moved | name = name, brand = Text.blankToMaybe model.brand }

                     else
                        moved
                    )
                )


canonicalAmount : String -> String
canonicalAmount =
    String.trim >> Number.normalizeDecimalSeparator


amounts : List NutrientField -> List NutrientAmount
amounts fields =
    List.filterMap
        (\field ->
            Maybe.map
                (\value ->
                    { code = field.code
                    , amount = AssistantChat.amountText value
                    , unit = field.unit
                    }
                )
                field.value
        )
        fields



-- VIEW


view : Env -> Model -> Element Msg
view env model =
    let
        ( title, body ) =
            case model.subject of
                FoodSubject _ ->
                    ( TidChatEditFood
                    , identityFields env model
                        ++ servingFields env model
                        ++ nutrientFields env TidChatPer100g model
                    )

                LogSubject log ->
                    ( TidChatEditEntry
                    , (if canEditValues model then
                        identityFields env model

                       else
                        [ Typography.subsectionTitle env.theme log.name ]
                      )
                        ++ portionFields env log model
                        ++ nutrientFields env TidChatTotal model
                    )
    in
    Element.el [ Element.width Element.fill, UiCommon.testId "chat-row-editor" ]
        (Surface.section env.theme
            { header = Just (Typography.sectionTitle env.theme (I18n.t env.language title))
            , body = errorView env model ++ body
            , footer = Just (actionsView env)
            }
        )


errorView : Env -> Model -> List (Element Msg)
errorView env model =
    case model.error of
        Just problem ->
            [ Feedback.errorBanner env.theme (problemMessage env.language problem) ]

        Nothing ->
            []


problemMessage : Language -> Problem -> String
problemMessage language problem =
    case problem of
        NameMissing ->
            I18n.t language TidFoodEditorErrorNameRequired

        AmountInvalid ->
            I18n.t language
                (TidFoodEditorErrorNumberGreaterThanZero (I18n.t language TidNutrientTableAmount))

        DateInvalid ->
            I18n.t language TidFoodEditorErrorInvalidDate

        NutrientInvalid code ->
            I18n.t language
                (TidChatErrorInvalidAmount (View.Nutrients.nutrientLabel language code))

        ServingInvalid unit ->
            I18n.t language (TidFoodEditorErrorNumberGreaterThanZero unit)


identityFields : Env -> Model -> List (Element Msg)
identityFields env model =
    [ UiInput.input env.theme
        { label = I18n.t env.language TidFoodEditorName
        , value = model.name
        , onChange = NameChanged
        }
    , UiInput.input env.theme
        { label = I18n.t env.language TidFoodEditorBrand
        , value = model.brand
        , onChange = BrandChanged
        }
    ]


portionFields : Env -> CardLog -> Model -> List (Element Msg)
portionFields env log model =
    [ UiInput.numericInput env.theme
        { label = labelWithUnit (I18n.t env.language TidNutrientTableAmount) log.quantity.unit
        , value = model.amount
        , onChange = AmountChanged
        }
    , UiInput.selectDropdown env.device
        env.theme
        env.language
        { label = I18n.t env.language TidTitleMeal
        , selected = model.mealSlot
        , options =
            ( Nothing, I18n.t env.language TidFoodEditorMealNone )
                :: List.map
                    (\slot -> ( Just slot, MealSlot.label env.language slot ))
                    MealSlot.all
        , onChange = MealSlotChanged
        , isOpen = model.mealSlotOpen
        , onToggle = MealSlotToggled
        }
    , UiInput.input env.theme
        { label = I18n.t env.language TidFoodEditorDateLabel
        , value = model.date
        , onChange = DateChanged
        }
    ]


servingFields : Env -> Model -> List (Element Msg)
servingFields env model =
    if List.isEmpty model.servings then
        []

    else
        [ Typography.subsectionTitle env.theme (I18n.t env.language TidFoodEditorServings)
        , fieldGrid
            (List.map
                (\field ->
                    UiInput.numericInput env.theme
                        { label = labelWithUnit ("1 " ++ field.unit) "g"
                        , value = field.grams
                        , onChange = ServingChanged field.unit
                        }
                )
                model.servings
            )
        ]


nutrientFields : Env -> TranslationId -> Model -> List (Element Msg)
nutrientFields env title model =
    [ Typography.subsectionTitle env.theme (I18n.t env.language title)
    , if canEditValues model then
        fieldGrid
            (List.map
                (\field ->
                    UiInput.numericInput env.theme
                        { label = nutrientLabel env.language field
                        , value = field.text
                        , onChange = NutrientChanged field.code
                        }
                )
                model.nutrients
            )

      else
        Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
            (List.map
                (\field ->
                    Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
                        [ Element.paragraph [ Element.width Element.fill ]
                            [ Element.text (nutrientLabel env.language field) ]
                        , Element.el (Element.alignRight :: Typography.numeral Typography.sizeBody)
                            (Element.text field.text)
                        ]
                )
                model.nutrients
            )
    ]


nutrientLabel : Language -> NutrientField -> String
nutrientLabel language field =
    labelWithUnit (View.Nutrients.nutrientLabel language field.code) field.unit


{-| Some nutrient names already end in their unit.
-}
labelWithUnit : String -> String -> String
labelWithUnit label unit =
    if String.isEmpty unit || String.endsWith ("(" ++ unit ++ ")") label then
        label

    else
        label ++ " (" ++ unit ++ ")"


fieldGrid : List (Element msg) -> Element msg
fieldGrid fields =
    Element.wrappedRow [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
        (List.map
            (Element.el [ Element.width (Element.fill |> Element.minimum fieldMinimumWidth) ])
            fields
        )


{-| Two amount fields fit side by side on the smallest phone.
-}
fieldMinimumWidth : Int
fieldMinimumWidth =
    136


actionsView : Env -> Element Msg
actionsView env =
    Element.wrappedRow [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
        [ button env Button.Primary TidChatDone DoneClicked
        , button env Button.Ghost TidCommonCancel CancelClicked
        , button env Button.DestructiveGhost TidChatRemoveFromCard RemoveClicked
        ]


button : Env -> Button.ButtonTone -> TranslationId -> Msg -> Element Msg
button env tone label onPress =
    Button.textButton env.device
        env.theme
        { tone = tone
        , width = Button.ContentWidth
        , label = I18n.t env.language label
        , onPress = onPress
        , submitState = Nothing
        , submittingLabel = Nothing
        , trailing = Nothing
        }
